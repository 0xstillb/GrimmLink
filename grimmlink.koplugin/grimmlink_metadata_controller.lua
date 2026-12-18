local M = {}

function M.install(Grimmlink, deps)
    deps = deps or {}
    local MetadataExtractor = deps.MetadataExtractor
    local json = deps.json
    local _ = deps._
    local T = deps.T
    local DEFAULTS = deps.DEFAULTS
    local cloneTable = deps.cloneTable
    local maybeNumber = deps.maybeNumber
    local normalizeMetadataRatingPayload = deps.normalizeMetadataRatingPayload
    local nowUtc = deps.nowUtc
    local parseIsoOrNil = deps.parseIsoOrNil
    local safeDbBoolCall = deps.safeDbBoolCall
    local safeDbValueCall = deps.safeDbValueCall
    local safeToString = deps.safeToString
    local shortPrefix = deps.shortPrefix
    local stableTextHash = deps.stableTextHash
    local READING_COMPLETION_RATING_STATE_KEY = deps.READING_COMPLETION_RATING_STATE_KEY or "grimmlink_rating_state"
    local buildReadingCompletionRatingState = deps.buildReadingCompletionRatingState
    local convertTenScaleRatingToSummaryRating = deps.convertTenScaleRatingToSummaryRating
    local tryReadSetting = deps.tryReadSetting
    local tryWriteSetting = deps.tryWriteSetting
    local tryFlushDocSettings = deps.tryFlushDocSettings
    local tryCloseDocSettings = deps.tryCloseDocSettings
    local InfoMessage = deps.InfoMessage
    local UIManager = deps.UIManager

    local function cloneForMetadata(value)
        if type(cloneTable) == "function" then
            return cloneTable(value)
        end
        if type(value) ~= "table" then
            return value
        end
        local out = {}
        for k, v in pairs(value) do
            out[k] = v
        end
        return out
    end

    local function isBlankMetadataValue(value)
        return value == nil or tostring(value) == ""
    end

    local function firstMetadataValue(...)
        for i = 1, select("#", ...) do
            local value = select(i, ...)
            if not isBlankMetadataValue(value) then
                return value
            end
        end
        return nil
    end

    local function mergeMetadataContextMissing(target, source)
        if type(target) ~= "table" then
            return target
        end
        source = type(source) == "table" and source or {}
        target.file_path = firstMetadataValue(target.file_path, target.filePath, target.path, target.file, source.file_path, source.filePath, source.path, source.file)
        target.file_hash = firstMetadataValue(target.file_hash, target.fileHash, target.book_hash, target.bookHash, target.current_hash, target.currentHash, source.file_hash, source.fileHash, source.book_hash, source.bookHash, source.current_hash, source.currentHash)
        target.initial_hash = firstMetadataValue(target.initial_hash, target.initialHash, source.initial_hash, source.initialHash)
        target.book_id = firstMetadataValue(target.book_id, target.bookId, source.book_id, source.bookId)
        target.book_file_id = firstMetadataValue(target.book_file_id, target.bookFileId, source.book_file_id, source.bookFileId)
        target.file_format = firstMetadataValue(target.file_format, target.fileFormat, target.book_type, target.bookType, source.file_format, source.fileFormat, source.book_type, source.bookType)
        return target
    end

function Grimmlink:getMetadataExtractionContext()
    local file_path = nil
    local file_hash = nil
    local initial_hash = nil
    local book_id = nil
    local book_file_id = nil

    if self.ui and self.ui.document and self.ui.document.file then
        file_path = tostring(self.ui.document.file)
        file_hash = self.ui.document.file_hash or self.ui.document.fileHash
            or self.ui.document.book_hash or self.ui.document.bookHash
            or self.ui.document.current_hash or self.ui.document.currentHash
        initial_hash = self.ui.document.initial_hash or self.ui.document.initialHash
        if self.current_session and self.current_session.file_path == file_path then
            file_hash = file_hash or self.current_session.file_hash
                or self.current_session.current_hash or self.current_session.currentHash
            initial_hash = initial_hash or self.current_session.initial_hash or self.current_session.initialHash
            book_id = self.current_session.book_id or self.current_session.bookId
            book_file_id = self.current_session.book_file_id or self.current_session.bookFileId
        end
    elseif self.current_session then
        file_path = self.current_session.file_path
        file_hash = self.current_session.file_hash
            or self.current_session.current_hash or self.current_session.currentHash
        initial_hash = self.current_session.initial_hash or self.current_session.initialHash
        book_id = self.current_session.book_id or self.current_session.bookId
        book_file_id = self.current_session.book_file_id or self.current_session.bookFileId
    end

    if not file_path or file_path == "" then
        return nil
    end

    if (not file_hash or file_hash == "") and type(self.resolveBookByFilePath) == "function" then
        local ok_cached, cached = pcall(self.resolveBookByFilePath, self, file_path)
        if ok_cached and type(cached) == "table" then
            file_hash = cached.file_hash or file_hash
            book_id = book_id or cached.book_id
            book_file_id = book_file_id or cached.book_file_id or cached.bookFileId
        end
    end

    if (not file_hash or file_hash == "") and type(self.calculateBookHash) == "function" then
        local ok_hash, computed_hash = pcall(self.calculateBookHash, self, file_path)
        if ok_hash then
            file_hash = computed_hash
        end
    end
    if not file_hash or file_hash == "" then
        file_hash = initial_hash
    end

    return {
        file_path = file_path,
        file_hash = file_hash,
        initial_hash = initial_hash,
        book_id = book_id,
        book_file_id = book_file_id,
    }
end

function Grimmlink:extractMetadataForContext(context)
    local empty = {
        rating = nil,
        highlights = {},
        bookmarks = {},
        counts = {
            rating_present = false,
            highlights_count = 0,
            notes_count = 0,
            bookmarks_count = 0,
        },
    }
    if not context or type(context) ~= "table" then
        return empty
    end
    if not MetadataExtractor or type(MetadataExtractor.extract) ~= "function" then
        return empty
    end

    local ui = self.ui
    if ui and ui.document and ui.document.file and context.file_path and ui.document.file ~= context.file_path then
        ui = nil
    end
    local ok, extracted = pcall(MetadataExtractor.extract, {
        file_path = context.file_path,
        doc_settings = ui and ui.doc_settings or nil,
        annotations = ui and ui.annotation and ui.annotation.annotations or nil,
    })
    if not ok or type(extracted) ~= "table" then
        return empty
    end

    extracted.highlights = type(extracted.highlights) == "table" and extracted.highlights or {}
    extracted.bookmarks = type(extracted.bookmarks) == "table" and extracted.bookmarks or {}
    extracted.counts = type(extracted.counts) == "table" and extracted.counts or {}
    extracted.counts.rating_present = extracted.rating ~= nil
    extracted.counts.highlights_count = tonumber(extracted.counts.highlights_count) or #extracted.highlights
    extracted.counts.notes_count = tonumber(extracted.counts.notes_count) or 0
    extracted.counts.bookmarks_count = tonumber(extracted.counts.bookmarks_count) or #extracted.bookmarks
    return extracted
end

function Grimmlink:buildMetadataDedupeKey(file_hash, item_type, payload)
    if not file_hash or file_hash == "" then
        return nil
    end

    local remote_key = payload and payload.grimmlink_source == "remote"
        and safeToString(payload.grimmlink_dedupe_key) or nil
    if remote_key and remote_key ~= "" then
        return remote_key
    end

    if item_type == "rating" then
        local normalized_rating = normalizeMetadataRatingPayload(payload)
        if not normalized_rating then
            return nil
        end
        return table.concat({ file_hash, "rating", normalized_rating.normalized }, ":")
    end

    if item_type == "annotation" then
        local datetime = safeToString(payload and payload.datetime) or ""
        local pos0 = safeToString(payload and payload.pos0) or ""
        local text_hash = stableTextHash((payload and payload.text) or (payload and payload.note) or "")
        return table.concat({ file_hash, "annotation", datetime, pos0, text_hash }, ":")
    end

    if item_type == "bookmark" then
        local datetime = safeToString(payload and payload.datetime) or ""
        local anchor = safeToString(payload and (payload.pos0 or payload.page or payload.pageno or payload.location)) or ""
        return table.concat({ file_hash, "bookmark", datetime, anchor }, ":")
    end

    return nil
end

-- Item identity is stable across edits. Only acknowledge the particular revision sent.
local function revision(payload)
    local parts = {}
    for _, key in ipairs({ "text", "title", "note", "notes", "chapter", "color", "drawer", "style",
        "page", "pos0", "pos1", "value", "rating", "scale", "reset", "deleted" }) do
        local field = payload[key]
        local value = (type(field) == "string" or type(field) == "number" or type(field) == "boolean")
            and tostring(field) or ""
        parts[#parts+1] = #value .. ":" .. value
    end
    return stableTextHash(table.concat(parts), true)
end

local function revisionKey(self, hash, kind, key, direction)
    return self:metadataCursorKey(hash, nil, nil, direction .. "-" .. kind) .. ":" .. stableTextHash(key, true)
end

function Grimmlink:queueMetadataFromContext(context, extracted, reason)
    local result = {
        queued = 0,
        skipped_synced = 0,
        failed = 0,
        total = 0,
    }

    if not self.enabled or not self.db or type(context) ~= "table" then
        return result
    end
    if not context.file_hash or context.file_hash == "" then
        return result
    end

    local items = {}
    if extracted and type(extracted.rating) == "table" and extracted.rating.raw then
        items[#items + 1] = {
            item_type = "rating",
            payload = {
                rating = extracted.rating.value or extracted.rating.raw,
                ratingScale = extracted.rating.scale or 5,
                ratingNormalized = extracted.rating.normalized,
                ratingRaw = extracted.rating.raw,
                datetime = nowUtc(),
                source = reason,
            },
        }
    end

    for _, annotation in ipairs((extracted and extracted.highlights) or {}) do
        if type(annotation) == "table" then
            items[#items + 1] = {
                item_type = "annotation",
                payload = annotation,
            }
        end
    end

    for _, bookmark in ipairs((extracted and extracted.bookmarks) or {}) do
        if type(bookmark) == "table" then
            items[#items + 1] = {
                item_type = "bookmark",
                payload = bookmark,
            }
        end
    end

    result.total = #items
    for _, item in ipairs(items) do
        local dedupe_key = self:buildMetadataDedupeKey(context.file_hash, item.item_type, item.payload)
        if dedupe_key then
            local is_synced
            if item.item_type == "rating" then
                local rating_key = self:metadataCursorKey(context.file_hash, nil, nil, "last-rating")
                is_synced = rating_key and safeDbValueCall(self.db, "getPluginSetting", nil, rating_key) == dedupe_key
            else
                local key = revisionKey(self, context.file_hash, item.item_type, dedupe_key, "local")
                local previous = safeDbValueCall(self.db, "getPluginSetting", nil, key)
                local known = safeDbBoolCall(self.db, "isMetadataItemSynced", context.file_hash, item.item_type, dedupe_key)
                    or safeDbBoolCall(self.db, "isRemoteMetadataItemApplied", context.file_hash, item.item_type, dedupe_key)
                if known and not previous then
                    -- Establish a baseline for legacy rows without replaying every book on upgrade.
                    previous = revision(item.payload)
                    safeDbBoolCall(self.db, "savePluginSetting", key, previous)
                end
                is_synced = known and previous == revision(item.payload)
            end
            local pending = safeDbValueCall(self.db, "pendingMetadataPayload", nil,
                context.file_hash, item.item_type, dedupe_key)
            local unchanged = false
            if pending then
                local ok, previous = pcall(json.decode, pending)
                unchanged = ok and type(previous) == "table" and revision(previous) == revision(item.payload)
            end
            if unchanged then
                -- Reuse the original timestamp and receipt across retries.
                result.queued = result.queued + 1
            elseif is_synced and not pending then
                result.skipped_synced = result.skipped_synced + 1
            else
                local payload_json = nil
                local queued_payload = cloneForMetadata(item.payload)
                local file_format = context.file_format or context.fileFormat
                if not file_format and context.file_path and type(self.getBookType) == "function" then
                    file_format = self:getBookType(context.file_path)
                end
                queued_payload.fileFormat = queued_payload.fileFormat or file_format
                local document = self.ui and self.ui.document
                local xp = queued_payload.pos0 or queued_payload.page
                if document and document.file == context.file_path and type(xp) == "string" and xp:match("^/")
                    and type(document.getEPubCFIFromXPointer) == "function" then
                    -- Preserve both formats while the matching book is open, so
                    -- a later offline replay doesn't need a second conversion.
                    local ok_cfi, cfi = pcall(document.getEPubCFIFromXPointer, document, xp)
                    if ok_cfi and type(cfi) == "string" and #cfi <= 500 and cfi:match("^epubcfi%(.+%)$") then
                        queued_payload.cfi = cfi
                    end
                end
                local ok_payload, encoded = pcall(json.encode, queued_payload)
                if ok_payload and encoded ~= nil then
                    payload_json = encoded
                end
                if payload_json and safeDbBoolCall(self.db, "upsertPendingMetadataItem", {
                    file_hash = context.file_hash,
                    book_id = context.book_id,
                    book_file_id = context.book_file_id,
                    item_type = item.item_type,
                    dedupe_key = dedupe_key,
                    payload_json = payload_json,
                }) then
                    result.queued = result.queued + 1
                else
                    result.failed = result.failed + 1
                end
            end
        else
            result.failed = result.failed + 1
        end
    end

    return result
end

function Grimmlink:resolveMetadataQueueContext(context_override)
    local context = type(context_override) == "table" and cloneForMetadata(context_override) or nil
    local fallback = self:getMetadataExtractionContext()

    if context then
        mergeMetadataContextMissing(context, fallback)
    else
        context = fallback
    end
    if type(context) ~= "table" then
        return nil
    end

    if (isBlankMetadataValue(context.file_hash) or isBlankMetadataValue(context.book_id) or isBlankMetadataValue(context.book_file_id))
        and not isBlankMetadataValue(context.file_path)
        and type(self.resolveBookByFilePath) == "function" then
        local ok_cached, cached = pcall(self.resolveBookByFilePath, self, context.file_path)
        if ok_cached and type(cached) == "table" then
            mergeMetadataContextMissing(context, cached)
        end
    end

    if isBlankMetadataValue(context.file_hash) and not isBlankMetadataValue(context.file_path)
        and type(self.calculateBookHash) == "function" then
        local ok_hash, computed_hash = pcall(self.calculateBookHash, self, context.file_path)
        if ok_hash and not isBlankMetadataValue(computed_hash) then
            context.file_hash = computed_hash
        end
    end
    if isBlankMetadataValue(context.file_hash) and not isBlankMetadataValue(context.initial_hash) then
        context.file_hash = context.initial_hash
    end

    return context
end

function Grimmlink:extractAndQueueCurrentMetadata(reason, context_override)
    if not self.enabled or not self.db then
        return nil
    end
    local context = self:resolveMetadataQueueContext(context_override)
    if not context then
        return nil
    end
    if not self:isTrackingEnabledForContext(context) then
        return nil
    end
    local ok_extract, extracted = pcall(self.extractMetadataForContext, self, context)
    if not ok_extract then
        self:logWarn("GrimmLink metadata extract failed:", extracted)
        return nil
    end
    local ok_queue, queued = pcall(self.queueMetadataFromContext, self, context, extracted, reason or "metadata")
    if not ok_queue then
        self:logWarn("GrimmLink metadata queue failed:", queued)
        return nil
    end
    return {
        context = context,
        extracted = extracted,
        queued = queued,
    }
end

function Grimmlink:showMetadataPreview()
    if not self.db then
        self:showMessage(_("Database not available"), 3)
        return
    end

    local context = self:getMetadataExtractionContext()
    if not context then
        self:showMessage(_("No active document to preview metadata"), 3)
        return
    end

    local ok_extract, extracted = pcall(self.extractMetadataForContext, self, context)
    if not ok_extract or type(extracted) ~= "table" then
        self:showMessage(_("Failed to preview metadata"), 3)
        return
    end
    local rating_text = _("none")
    if extracted.rating and extracted.rating.raw then
        if tonumber(extracted.rating.scale) == 10 and tonumber(extracted.rating.value) then
            rating_text = T(_("%1/10 (KOReader %2/5)"), extracted.rating.value, extracted.rating.raw)
        else
            rating_text = T(_("%1/5 (normalized %2)"), extracted.rating.raw, extracted.rating.normalized or "-")
        end
    end

    local pending_count = safeDbValueCall(self.db, "getPendingMetadataCount", 0)
    self:showMessage(T(
        _("Metadata Preview\nRating: %1\nHighlights: %2\nNotes: %3\nBookmarks: %4\nPending metadata: %5"),
        rating_text,
        extracted.counts and extracted.counts.highlights_count or 0,
        extracted.counts and extracted.counts.notes_count or 0,
        extracted.counts and extracted.counts.bookmarks_count or 0,
        pending_count
    ), 5)
end

function Grimmlink:buildMetadataRatingPayload(row, payload)
    local rating_payload = normalizeMetadataRatingPayload(payload)
    if not rating_payload then
        return nil
    end
    return {
        dedupeKey = row.dedupe_key,
        value = rating_payload.value,
        scale = rating_payload.scale,
        source = "koreader",
        updatedAt = parseIsoOrNil(payload and payload.datetime),
    }
end

local function uploadLocation(payload)
    local pos0 = payload.pos0 or (type(payload.page) == "string" and payload.page:match("^/.*") or nil)
    local page, pageno = tonumber(payload.page), tonumber(payload.pageno)
    if type(pos0) == "string" and pos0:match("^/") then page, pageno = nil, nil end
    return page or pageno, { kind = "koreader", pos0 = pos0, pos1 = payload.pos1,
        pageno = pageno, raw = payload.location, cfi = payload.cfi }
end

-- KOReader stores palette names. The Grimmory bookmark API validates hex colors.
local colors = {
    red = "#FF3300", orange = "#FF8800", yellow = "#FFFF33", green = "#00AA66",
    olive = "#88FF77", cyan = "#00FFEE", blue = "#0066FF", purple = "#EE00FF", gray = "#808080",
}

local function readerColor(value)
    if not value then return end
    for name, hex in pairs(colors) do
        if value:upper() == hex then return name end
    end
    return value
end

function Grimmlink:buildMetadataAnnotationPayload(row, payload)
    payload = payload or {}
    local page, location = uploadLocation(payload)
    return {
        dedupeKey = row.dedupe_key,
        type = "highlight",
        text = payload.text,
        note = payload.note,
        color = colors[payload.color] or payload.color,
        drawer = payload.drawer,
        style = payload.style,
        chapter = payload.chapter,
        page = page,
        location = location,
        createdAt = parseIsoOrNil(payload.datetime),
        updatedAt = parseIsoOrNil(payload.datetime),
    }
end

function Grimmlink:buildMetadataBookmarkPayload(row, payload)
    payload = payload or {}
    local bookmark_title = payload.title or payload.text
    local page, location = uploadLocation(payload)
    return {
        dedupeKey = row.dedupe_key,
        title = bookmark_title,
        notes = payload.notes or payload.note,
        chapter = payload.chapter,
        page = page,
        location = location,
        createdAt = parseIsoOrNil(payload.datetime),
        updatedAt = parseIsoOrNil(payload.datetime),
    }
end

function Grimmlink:markMetadataRowSynced(row, server_id)
    local marked = safeDbBoolCall(self.db, "markMetadataItemSynced", {
        file_hash = row.file_hash,
        book_id = row.book_id,
        item_type = row.item_type,
        dedupe_key = row.dedupe_key,
        server_id = server_id,
    })
    if not marked then return false end
    if row.item_type == "rating" then
        local rating_key = self:metadataCursorKey(row.file_hash, nil, nil, "last-rating")
        if rating_key then safeDbBoolCall(self.db, "savePluginSetting", rating_key, row.dedupe_key) end
    elseif row.payload_json then
        local ok, payload = pcall(json.decode, row.payload_json)
        if ok and type(payload) == "table" then
            local key = revisionKey(self, row.file_hash, row.item_type, row.dedupe_key, "local")
            if not safeDbBoolCall(self.db, "savePluginSetting", key, revision(payload)) then return false end
        end
    end
    return safeDbBoolCall(self.db, "deletePendingMetadataItem", row.id, row.payload_json)
end

function Grimmlink:metadataCursorKey(file_hash, book_id, book_file_id, item_type)
    local identity = safeToString(file_hash)
    if identity == "" then
        identity = "book:" .. safeToString(book_id)
    end
    if identity == "book:" then
        identity = "book_file:" .. safeToString(book_file_id)
    end
    if identity == "book_file:" then
        return nil
    end

    local server = safeToString(self.active_url)
    if server == "" and self.api then
        server = safeToString(self.api.server_url)
    end
    if server == "" then
        server = safeToString(self.server_url)
    end
    server = server:gsub("/+$", ""):lower()

    local username = safeToString(self.username)
    local normalized_type = safeToString(item_type):lower()
    if normalized_type == "" then
        normalized_type = "all"
    end

    return table.concat({
        "metadata_cursor:v2",
        stableTextHash(server),
        stableTextHash(username),
        stableTextHash(identity),
        normalized_type,
    }, ":")
end

local function normalizeMetadataCursor(cursor)
    if type(cursor) ~= "string" then
        return nil
    end
    local text = cursor:match("^%s*(.-)%s*$")
    if text == "" then
        return nil
    end
    if text:match("^function:") then
        return nil
    end
    if text:match("^m1%.[A-Za-z0-9_%-]+$") then return text end
    if text:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.%d+Z$")
        or text:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$")
        or text:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d%.%d+[+-]%d%d:%d%d$")
        or text:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%d[+-]%d%d:%d%d$") then
        return text
    end
    return nil
end

local function clearMetadataCursorSetting(db, key)
    if type(key) ~= "string" or key == "" then
        return false
    end
    if db and type(db.deletePluginSetting) == "function" then
        return safeDbBoolCall(db, "deletePluginSetting", key)
    end
    return safeDbBoolCall(db, "savePluginSetting", key, "")
end

function Grimmlink:getMetadataCursor(file_hash, book_id, book_file_id, item_type)
    local key = self:metadataCursorKey(file_hash, book_id, book_file_id, item_type)
    if not key then
        return nil
    end
    local cursor = safeDbValueCall(self.db, "getPluginSetting", nil, key)
    local normalized = normalizeMetadataCursor(cursor)
    if normalized then
        return normalized
    end
    if cursor ~= nil and cursor ~= "" then
        clearMetadataCursorSetting(self.db, key)
    end
    return nil
end

function Grimmlink:saveMetadataCursor(file_hash, book_id, book_file_id, cursor, item_type)
    local normalized = normalizeMetadataCursor(cursor)
    if not normalized then
        return false
    end
    local key = self:metadataCursorKey(file_hash, book_id, book_file_id, item_type)
    if not key then
        return false
    end
    return safeDbBoolCall(self.db, "savePluginSetting", key, normalized)
end

local function normalizeRemoteMetadataType(value)
    local text = safeToString(value)
    if not text or text == "" then
        return nil
    end
    text = text:lower()
    if text == "rating" or text == "annotation" or text == "bookmark" then
        return text
    end
    return nil
end

local function remoteItemDedupeKey(item)
    if type(item) ~= "table" then
        return nil
    end
    return safeToString(item.dedupeKey or item.dedupe_key or item.dedupe or item.id)
end

local function remoteItemPayload(item)
    if type(item) ~= "table" then
        return nil
    end
    if type(item.payload) == "table" then
        return item.payload
    end
    local payload_json = item.payloadJson or item.payload_json
    if type(payload_json) == "string" and payload_json ~= "" and json and type(json.decode) == "function" then
        local ok, decoded = pcall(json.decode, payload_json)
        if ok and type(decoded) == "table" then
            return decoded
        end
    end
    return nil
end

local function remoteItemDeviceId(item)
    if type(item) ~= "table" then
        return nil
    end
    local raw = item.deviceId or item.device_id or item.sourceDeviceId or item.source_device_id
    if type(raw) ~= "string" then
        return nil
    end
    return safeToString(raw)
end

local function firstNonEmpty(...)
    for i = 1, select("#", ...) do
        local value = select(i, ...)
        if type(value) == "string" or type(value) == "number" then
            local text = safeToString(value)
            if text and text ~= "" and not text:match("^function:%s*0[xX]%x+$") then
                return text
            end
        end
    end
    return nil
end

local function firstNumber(...)
    for i = 1, select("#", ...) do
        local candidate = select(i, ...)
        local value = tonumber(candidate)
        if value then
            return value
        end
    end
    return nil
end

local function payloadLocation(payload)
    if type(payload) ~= "table" then
        return {}
    end
    if type(payload.location) == "table" then
        return payload.location
    end
    return {}
end

local function pdfBookmarkPage(payload)
    local location = payloadLocation(payload)
    local page = firstNumber(payload and payload.page, payload and payload.pageno, location.pageno)
    if not page or page < 1 then
        return nil
    end
    return math.floor(page)
end

local function isPdfMetadataContext(context)
    if type(context) ~= "table" then
        return false
    end
    local format = safeToString(context.file_format or context.fileFormat or context.book_type or context.bookType):lower()
    if format == "pdf" then
        return true
    end
    local file_path = safeToString(context.file_path or context.filePath):lower()
    return file_path:match("%.pdf$") ~= nil
end

local function isGrimmoryWebBookmark(item, payload)
    if type(item) ~= "table" then
        return false
    end
    local device_id = safeToString(remoteItemDeviceId(item))
    local device = safeToString(item.device or item.sourceDevice or item.source_device):lower()
    local source = safeToString(payload and payload.source):lower()
    return device_id == "" and (device == "grimmory web" or source == "grimmory-web")
end

local function addUniquePage(pages, page_index, page)
    if page == nil or page_index[page] then
        return
    end
    page_index[page] = true
    pages[#pages + 1] = page
end

local function sortPages(pages)
    table.sort(pages, function(a, b)
        return tonumber(a) < tonumber(b)
    end)
    return pages
end

local function normalizeRemoteRatingPayload(payload)
    if type(payload) ~= "table" then
        return nil
    end

    -- Defensive compatibility: the first backend island draft stored the whole
    -- batch request for rating rows. Prefer the nested rating object when seen.
    if type(payload.rating) == "table" then
        payload = payload.rating
    end

    local value = tonumber(payload.value or payload.ratingNormalized or payload.normalized or payload.rating or payload.ratingRaw)
    if not value then
        return nil
    end
    value = math.floor(value + 0.5)

    local scale = tonumber(payload.scale or payload.ratingScale)
    if not scale then
        if payload.ratingNormalized or payload.normalized or payload.value then
            scale = 10
        else
            scale = 5
        end
    end
    scale = math.floor(scale + 0.5)

    local ten_scale = nil
    local summary_rating = nil
    if scale == 10 then
        if value < 1 or value > 10 then
            return nil
        end
        ten_scale = value
        summary_rating = type(convertTenScaleRatingToSummaryRating) == "function"
            and convertTenScaleRatingToSummaryRating(ten_scale)
            or math.ceil(ten_scale / 2)
    elseif scale == 5 then
        if value < 1 or value > 5 then
            return nil
        end
        summary_rating = value
        ten_scale = math.max(1, math.min(10, value * 2))
    else
        return nil
    end

    if not summary_rating or summary_rating < 1 or summary_rating > 5 then
        return nil
    end
    return {
        value = ten_scale,
        scale = 10,
        summary_rating = summary_rating,
    }
end

local function extractSingle(entry, kind)
    local result = MetadataExtractor.extract({ doc_settings = {}, annotations = { entry } })
    local values = kind == "bookmark" and result.bookmarks or result.highlights
    return values[1]
end

local function findEntry(self, annotations, hash, kind, key)
    for index, entry in ipairs(annotations) do
        local existing = entry.grimmlink_dedupe_key or entry.dedupeKey or entry.dedupe_key
        if not existing and hash and key:sub(1, #hash + 1) == hash .. ":" then
            local value = extractSingle(entry, kind)
            if value then existing = self:buildMetadataDedupeKey(hash, kind, value) end
        end
        if existing == key then return index end
    end
end
local function annotationListHasBookmarkLocation(annotations, payload)
    if type(annotations) ~= "table" or type(payload) ~= "table" then
        return false
    end
    local location = payloadLocation(payload)
    local page = firstNumber(payload.page, payload.pageno, location.pageno)
    local anchor = firstNonEmpty(payload.pos0, location.pos0, location.cfi, payload.location, location.raw)
    for _, entry in pairs(annotations) do
        if type(entry) == "table" and firstNonEmpty(entry.pos1) == nil then
            local existing_page = firstNumber(entry.page, entry.pageno)
            local existing_anchor = firstNonEmpty(entry.pos0, entry.location, entry.page)
            if page ~= nil and existing_page == page then
                return true
            end
            if anchor ~= nil and existing_anchor ~= nil
                and safeToString(existing_anchor) == safeToString(anchor) then
                return true
            end
        end
    end
    return false
end

function Grimmlink:getMetadataFilePathForIdentity(file_hash, book_id)
    local current = self:getMetadataExtractionContext()
    if current and current.file_path and current.file_path ~= "" then
        if (file_hash and current.file_hash == file_hash) or (book_id and tostring(current.book_id or "") == tostring(book_id)) then
            return current.file_path
        end
    end
    if self.db then
        if file_hash and file_hash ~= "" and type(self.db.getBookByHash) == "function" then
            local cached = safeDbValueCall(self.db, "getBookByHash", nil, file_hash)
            if type(cached) == "table" and cached.file_path and cached.file_path ~= "" then
                return cached.file_path
            end
        end
        if book_id and type(self.db.getLatestBookPathByBookId) == "function" then
            local cached_path = safeDbValueCall(self.db, "getLatestBookPathByBookId", nil, book_id)
            if cached_path and cached_path ~= "" then
                return cached_path
            end
        end
    end
    return nil
end

function Grimmlink:applyPulledRating(doc_settings, item, payload)
    if payload.reset == true then
        local summary = type(tryReadSetting) == "function" and tryReadSetting(doc_settings, "summary") or nil
        summary = type(summary) == "table" and cloneForMetadata(summary) or {}
        summary.rating = nil
        if not tryWriteSetting(doc_settings, "summary", summary)
            or not tryWriteSetting(doc_settings, READING_COMPLETION_RATING_STATE_KEY, nil) then
            return false, "rating_reset_write_failed"
        end
        doc_settings.summary = summary
        return true, "rating_reset"
    end
    local rating = normalizeRemoteRatingPayload(payload)
    if not rating then
        return false, "invalid_rating"
    end

    local summary = type(tryReadSetting) == "function" and tryReadSetting(doc_settings, "summary") or nil
    if type(summary) ~= "table" then
        summary = type(doc_settings.summary) == "table" and cloneForMetadata(doc_settings.summary) or {}
    else
        summary = cloneForMetadata(summary)
    end
    summary.rating = rating.summary_rating
    local exact = type(buildReadingCompletionRatingState) == "function"
        and buildReadingCompletionRatingState(rating.value, rating.summary_rating) or rating
    if not tryWriteSetting(doc_settings, "summary", summary)
        or not tryWriteSetting(doc_settings, READING_COMPLETION_RATING_STATE_KEY, exact) then
        return false, "rating_write_failed"
    end
    doc_settings.summary = summary
    return true, "rating_applied"
end

function Grimmlink:buildRemoteBookmarkEntry(item, payload, as_annotation_note)
    local location = payloadLocation(payload)
    local text = firstNonEmpty(payload.title, payload.text, payload.highlight)
    local notes = firstNonEmpty(payload.notes, payload.note)
    local page = firstNonEmpty(payload.page, payload.pageno, location.pageno)
    local pos0 = firstNonEmpty(payload.pos0, location.pos0)
    return {
        page = pos0 and pos0:match("^/") and pos0 or tonumber(page) or page or pos0,
        pageno = firstNumber(payload.pageno, location.pageno, page),
        location = firstNonEmpty(payload.raw, location.raw, location.cfi, pos0),
        text = text,
        title = text or (as_annotation_note and _("Remote annotation") or _("Remote bookmark")),
        note = notes,
        datetime = firstNonEmpty(payload.createdAt, payload.created_at, payload.datetime, payload.updatedAt, payload.updated_at,
            item.clientUpdatedAt, item.updatedAt, item.syncedAt, nowUtc()),
        chapter = firstNonEmpty(payload.chapter),
        grimmlink_remote_id = safeToString(item.id),
        grimmlink_dedupe_key = remoteItemDedupeKey(item),
        grimmlink_source = "remote",
        grimmlink_remote_type = normalizeRemoteMetadataType(item.type),
    }
end

function Grimmlink:getVisiblePdfBookmarkPageIndex(context)
    local page_index = {}
    local pages = {}
    if not isPdfMetadataContext(context) or not self.ui then
        return page_index, pages, false
    end

    local active_file = self.ui.document and safeToString(self.ui.document.file) or ""
    local context_file = safeToString(context and (context.file_path or context.filePath))
    if active_file ~= "" and context_file ~= "" and active_file ~= context_file then
        return page_index, pages, false
    end

    local used_bookmark_api = false
    local bookmark = self.ui.bookmark
    if bookmark and type(bookmark.getBookmarkedPages) == "function" then
        local ok, bookmarked_pages = pcall(bookmark.getBookmarkedPages, bookmark)
        if ok and type(bookmarked_pages) == "table" then
            used_bookmark_api = true
            for page, types in pairs(bookmarked_pages) do
                if type(types) == "table" and types.bookmark == true then
                    addUniquePage(pages, page_index, firstNumber(page))
                end
            end
        end
    end

    if not used_bookmark_api and self.ui.annotation and type(self.ui.annotation.annotations) == "table" then
        pcall(function()
            for _, entry in pairs(self.ui.annotation.annotations) do
                if type(entry) == "table" and not entry.drawer then
                    addUniquePage(pages, page_index, firstNumber(entry.page, entry.pageno))
                end
            end
        end)
        used_bookmark_api = true
    end

    return page_index, sortPages(pages), used_bookmark_api
end

function Grimmlink:applyPulledPdfWebBookmark(context, doc_settings, item, payload, page)
    local entry = {
        page = page,
        pageno = page,
        text = firstNonEmpty(payload.title, payload.text, payload.highlight),
        note = firstNonEmpty(payload.notes, payload.note),
        chapter = firstNonEmpty(payload.chapter),
        datetime = firstNonEmpty(payload.createdAt, payload.created_at, payload.datetime, payload.updatedAt, payload.updated_at,
            item.clientUpdatedAt, item.updatedAt, item.syncedAt, nowUtc()),
        grimmlink_remote_id = safeToString(item.id),
        grimmlink_dedupe_key = remoteItemDedupeKey(item),
        grimmlink_source = "remote",
        grimmlink_remote_type = "bookmark",
    }

    local annotation = self.ui and self.ui.annotation or nil
    local active_doc_settings = self.ui and self.ui.doc_settings or nil
    local active_file = self.ui and self.ui.document and safeToString(self.ui.document.file) or ""
    local context_file = safeToString(context and (context.file_path or context.filePath))
    local can_apply_live = doc_settings == active_doc_settings
        and (active_file == "" or context_file == "" or active_file == context_file)
    if can_apply_live and annotation and type(annotation.annotations) == "table"
        and type(annotation.addItem) == "function" then
        local ok_add, index = pcall(annotation.addItem, annotation, entry)
        if not ok_add or not index then
            return false, "bookmark_add_failed"
        end
        doc_settings.annotations = annotation.annotations
        if type(tryWriteSetting) == "function" then
            tryWriteSetting(doc_settings, "annotations", annotation.annotations)
        end
        return true, "bookmark_applied", entry
    end

    local annotations = type(tryReadSetting) == "function" and tryReadSetting(doc_settings, "annotations") or nil
    if type(annotations) ~= "table" then
        annotations = type(doc_settings.annotations) == "table" and cloneForMetadata(doc_settings.annotations) or {}
    else
        annotations = cloneForMetadata(annotations)
    end
    table.insert(annotations, entry)
    doc_settings.annotations = annotations
    if type(tryWriteSetting) == "function" then
        tryWriteSetting(doc_settings, "annotations", annotations)
    end
    return true, "bookmark_applied", entry
end

function Grimmlink:buildRemoteAnnotationEntry(item, payload)
    local location = payloadLocation(payload)
    local pos0 = firstNonEmpty(payload.pos0, location.pos0)
    local pos1 = firstNonEmpty(payload.pos1, location.pos1)
    local start = MetadataExtractor.decodePosition(pos0)
    local finish, boxes = MetadataExtractor.decodePosition(pos1)
    local pdf = start and finish and start.page == finish.page and #boxes > 0
    if not pos0 or not pos1 or pos0:match("^table:") or pos1:match("^table:")
        or ((pos0:match("^glpdf1:") or pos1:match("^glpdf1:")) and not pdf) then
        return self:buildRemoteBookmarkEntry(item, payload, true), "downgraded_to_note"
    end
    return {
        text = firstNonEmpty(payload.text, payload.highlight, payload.title),
        note = firstNonEmpty(payload.note, payload.notes),
        datetime = firstNonEmpty(payload.createdAt, payload.created_at, payload.datetime, payload.updatedAt, payload.updated_at,
            item.clientUpdatedAt, item.updatedAt, item.syncedAt, nowUtc()),
        page = pdf and start.page or pos0,
        pageno = firstNumber(payload.pageno, location.pageno, payload.page),
        pboxes = pdf and boxes or nil,
        chapter = firstNonEmpty(payload.chapter),
        color = readerColor(firstNonEmpty(payload.color)),
        drawer = firstNonEmpty(payload.drawer, payload.style) or "lighten",
        pos0 = pdf and start or pos0,
        pos1 = pdf and finish or pos1,
        location = firstNonEmpty(payload.raw, location.raw, location.cfi, pos0),
        grimmlink_remote_id = safeToString(item.id),
        grimmlink_dedupe_key = remoteItemDedupeKey(item),
        grimmlink_source = "remote",
        grimmlink_remote_type = "annotation",
    }, "annotation_applied"
end

function Grimmlink:appendPulledAnnotationLikeItem(doc_settings, item, payload, hash)
    local active_annotation = self.ui and self.ui.doc_settings == doc_settings and self.ui.annotation or nil
    local annotations = active_annotation and active_annotation.annotations or nil
    if type(annotations) ~= "table" then
        annotations = type(tryReadSetting) == "function" and tryReadSetting(doc_settings, "annotations") or nil
    end
    if type(annotations) ~= "table" then
        annotations = type(doc_settings.annotations) == "table" and cloneForMetadata(doc_settings.annotations) or {}
    elseif not active_annotation then
        annotations = cloneForMetadata(annotations)
    end
    local dedupe_key = remoteItemDedupeKey(item)
    local entry, status
    local item_type = normalizeRemoteMetadataType(item.type)
    local index = findEntry(self, annotations, hash, item_type, dedupe_key)
    if (item_type == "bookmark" or item_type == "annotation") and payload.positionConversionError then
        return false, safeToString(payload.positionConversionError)
    end
    if not index and item_type == "bookmark" and annotationListHasBookmarkLocation(annotations, payload) then
        return true, "already_at_location"
    end
    if item_type == "annotation" then
        entry, status = self:buildRemoteAnnotationEntry(item, payload)
    else
        entry, status = self:buildRemoteBookmarkEntry(item, payload, false), "bookmark_applied"
    end
    if type(entry) ~= "table" then
        return false, "invalid_annotation"
    end

    if active_annotation and not entry.page then return false, "missing_native_anchor" end
    if index then
        local previous = annotations[index]
        -- Preserve native geometry, sort order and KOReader-only fields for text edits.
        local updated = cloneForMetadata(previous)
        updated.text, updated.note, updated.notes = entry.text, entry.note, nil
        updated.color, updated.title = entry.color or previous.color, entry.title
        updated.grimmlink_source, updated.grimmlink_dedupe_key = "remote", dedupe_key
        updated.grimmlink_remote_type, updated.grimmlink_remote_id = item_type, entry.grimmlink_remote_id
        annotations[index] = updated
        if not tryWriteSetting(doc_settings, "annotations", annotations) then
            annotations[index] = previous
            return false, "annotation_update_failed"
        end
        doc_settings.annotations = annotations
        return true, status, updated
    end
    if active_annotation and type(active_annotation.addItem) == "function" then
        local ok_add, index = pcall(active_annotation.addItem, active_annotation, entry)
        if not ok_add or not index then
            return false, "live_annotation_add_failed"
        end
        doc_settings.annotations = active_annotation.annotations
        if type(tryWriteSetting) == "function"
            and not tryWriteSetting(doc_settings, "annotations", active_annotation.annotations) then
            pcall(table.remove, active_annotation.annotations, index)
            return false, "live_annotation_save_failed"
        end
        if Event and type(self.ui.handleEvent) == "function" then
            pcall(self.ui.handleEvent, self.ui, Event:new("AnnotationsModified", {
                entry,
                index_modified = index,
            }))
        end
        return true, status, entry
    end

    table.insert(annotations, entry)
    if not tryWriteSetting(doc_settings, "annotations", annotations) then return false, "annotation_write_failed" end
    doc_settings.annotations = annotations
    return true, status, entry
end

function Grimmlink:applyPulledMetadataItem(doc_settings, item, hash)
    local item_type = normalizeRemoteMetadataType(item and item.type)
    local payload = remoteItemPayload(item)
    if not item_type or type(payload) ~= "table" then
        return false, "invalid_item"
    end
    if item_type == "rating" then
        if not self.rating_sync_enabled then
            return true, "rating_disabled"
        end
        return self:applyPulledRating(doc_settings, item, payload)
    end
    if item_type == "annotation" then
        if not self.annotations_sync_enabled then
            return true, "annotation_disabled"
        end
        return self:appendPulledAnnotationLikeItem(doc_settings, item, payload, hash)
    end
    if item_type == "bookmark" then
        if not self.bookmarks_sync_enabled then
            return true, "bookmark_disabled"
        end
        return self:appendPulledAnnotationLikeItem(doc_settings, item, payload, hash)
    end
    return false, "unsupported_item_type"
end

function Grimmlink:applyRemoteMetadataDeletion(context, doc_settings, item)
    local kind = normalizeRemoteMetadataType(item.type)
    if kind ~= "bookmark" and kind ~= "annotation" then return false, "unsupported_deletion" end
    local key = remoteItemDedupeKey(item)
    local active = self.ui and self.ui.doc_settings == doc_settings and self.ui.annotation
    local annotations = active and self.ui.annotation.annotations or tryReadSetting(doc_settings, "annotations")
    if type(annotations) ~= "table" then return true, "already_deleted" end
    local matched = {}
    for index, entry in ipairs(annotations) do
        local entry_key = type(entry) == "table" and entry.grimmlink_dedupe_key or nil
        if not entry_key and type(entry) == "table" and MetadataExtractor and type(MetadataExtractor.extract) == "function" then
            local ok, extracted = pcall(MetadataExtractor.extract, { doc_settings = doc_settings, annotations = { entry } })
            if ok and extracted then
                local values = kind == "bookmark" and extracted.bookmarks or extracted.highlights
                if type(values) == "table" and values[1] then
                    entry_key = self:buildMetadataDedupeKey(context.file_hash, kind, values[1])
                end
            end
        end
        if entry_key == key then matched[#matched + 1] = index end
    end
    for i = #matched, 1, -1 do
        local index = matched[i]
        if active then
            local bookmark = self.ui.bookmark
            if not bookmark or type(bookmark.removeItem) ~= "function" then return false, "live_delete_unavailable" end
            local ok = pcall(bookmark.removeItem, bookmark, annotations[index], index)
            if not ok then return false, "live_delete_failed" end
        else
            table.remove(annotations, index)
        end
    end
    if #matched == 0 then return true, "already_deleted" end
    doc_settings.annotations = annotations
    if type(tryWriteSetting) == "function" and not tryWriteSetting(doc_settings, "annotations", annotations) then
        return false, "delete_write_failed"
    end
    return true, "metadata_deleted"
end

local function remoteRevision(item)
    local payload = remoteItemPayload(item)
    return type(payload) == "table" and ((firstNonEmpty(item.contentHash) or "") .. ":" .. revision(payload)) or ""
end

function Grimmlink:markRemoteMetadataItemApplied(context, item, status, entry)
    local item_type = normalizeRemoteMetadataType(item and item.type)
    local dedupe_key = remoteItemDedupeKey(item)
    if not self.db or not context or not context.file_hash or not item_type or not dedupe_key then
        return false
    end
    local hash = context.file_hash
    if item_type == "rating" and (status == "rating_applied" or status == "rating_reset") then
        local rating = normalizeRemoteRatingPayload(remoteItemPayload(item))
        local key = self:metadataCursorKey(hash, nil, nil, "last-rating")
        safeDbBoolCall(self.db, "savePluginSetting", key, rating and hash .. ":rating:" .. rating.value or "")
    elseif entry then
        local value = extractSingle(entry, item_type)
        if value then
            local key = revisionKey(self, hash, item_type, dedupe_key, "local")
            safeDbBoolCall(self.db, "savePluginSetting", key, revision(value))
        end
    end
    local key = revisionKey(self, hash, item_type, item_type == "rating" and "current" or dedupe_key, "remote")
    safeDbBoolCall(self.db, "savePluginSetting", key, remoteRevision(item))
    return safeDbBoolCall(self.db, "markRemoteMetadataItemApplied", {
        file_hash = context.file_hash,
        -- KOReader's JSON decoder represents null with a function. Only
        -- scalar values may reach the SQLite statement.
        book_id = firstNumber(item.bookId, context.book_id),
        book_file_id = firstNumber(item.bookFileId, context.book_file_id),
        item_type = item_type,
        dedupe_key = dedupe_key,
        remote_id = firstNonEmpty(item.id),
        payload_json = firstNonEmpty(item.payloadJson, item.payload_json),
        status = status,
    })
end

local function addMetadataSkipReason(result, reason)
    local normalized = safeToString(reason)
    if normalized == "" then
        normalized = "unspecified"
    end
    result.skipped_reasons = result.skipped_reasons or {}
    result.skipped_reasons[normalized] = (result.skipped_reasons[normalized] or 0) + 1
end

local function addMetadataFailureReason(result, reason)
    local normalized = safeToString(reason)
    if normalized == "" then
        normalized = "unspecified"
    end
    result.failed_reasons = result.failed_reasons or {}
    result.failed_reasons[normalized] = (result.failed_reasons[normalized] or 0) + 1
end

function Grimmlink:applyPulledMetadataItems(context, items)
    local result = {
        applied = 0,
        skipped = 0,
        failed = 0,
        changed = false,
        deferred = 0,
        skipped_reasons = {},
        failed_reasons = {},
        remote_web_pages = {},
        visible_local_pages = {},
        missing_web_pages = {},
        applied_pages = {},
        skipped_duplicate_pages = {},
        failed_pages = {},
    }
    if type(items) ~= "table" or #items == 0 then
        return result
    end
    if not context or not context.file_hash or context.file_hash == "" then
        result.failed = #items
        result.reason = "missing_file_hash"
        addMetadataFailureReason(result, result.reason)
        return result
    end

    context.file_path = context.file_path or self:getMetadataFilePathForIdentity(context.file_hash, context.book_id)
    local doc_settings = nil
    local should_close = false
    local doc_settings_loaded = false
    local pdf_context = isPdfMetadataContext(context)
    local visible_pdf_pages = {}
    local visible_pdf_source_available = false
    if pdf_context then
        visible_pdf_pages, result.visible_local_pages, visible_pdf_source_available =
            self:getVisiblePdfBookmarkPageIndex(context)
    end
    local remote_web_page_index = {}
    local missing_web_page_index = {}
    local applied_page_index = {}
    local skipped_duplicate_page_index = {}
    local failed_page_index = {}
    local pending_applied = {}

    for _, item in ipairs(items) do
        local item_type = normalizeRemoteMetadataType(item and item.type)
        local dedupe_key = remoteItemDedupeKey(item)
        local payload = remoteItemPayload(item)
        local stored = item_type and dedupe_key and safeDbValueCall(self.db, "getPluginSetting", nil,
            revisionKey(self, context.file_hash, item_type, item_type == "rating" and "current" or dedupe_key, "remote"))
        local changed = (stored and stored ~= remoteRevision(item))
            or (not stored and type(item) == "table" and firstNonEmpty(item.contentHash) ~= nil
                and safeDbBoolCall(self.db, "isRemoteMetadataItemApplied", context.file_hash, item_type, dedupe_key))
        local is_pdf_bookmark = pdf_context and item_type == "bookmark" and type(payload) == "table"
        local pdf_page = is_pdf_bookmark and pdfBookmarkPage(payload) or nil
        local is_web_pdf_bookmark = is_pdf_bookmark and isGrimmoryWebBookmark(item, payload)
        local repair_missing_web_bookmark = is_web_pdf_bookmark and visible_pdf_source_available
            and pdf_page ~= nil and not visible_pdf_pages[pdf_page]
        if is_web_pdf_bookmark and pdf_page then
            addUniquePage(result.remote_web_pages, remote_web_page_index, pdf_page)
            if repair_missing_web_bookmark then
                addUniquePage(result.missing_web_pages, missing_web_page_index, pdf_page)
            end
        end
        if not item_type then
            result.skipped = result.skipped + 1
            addMetadataSkipReason(result, "unsupported_type:" .. safeToString(item and item.type))
        elseif not dedupe_key or dedupe_key == "" then
            result.skipped = result.skipped + 1
            addMetadataSkipReason(result, "missing_dedupe_key")
        elseif type(payload) ~= "table" then
            self:markRemoteMetadataItemApplied(context, item, "skipped_malformed_payload")
            result.skipped = result.skipped + 1
            addMetadataSkipReason(result, "malformed_payload")
        elseif item_type == "rating" and not self.rating_sync_enabled then
            result.deferred = result.deferred + 1
            result.skipped = result.skipped + 1
            addMetadataSkipReason(result, "rating_disabled")
        elseif item_type == "annotation" and not self.annotations_sync_enabled then
            result.deferred = result.deferred + 1
            result.skipped = result.skipped + 1
            addMetadataSkipReason(result, "annotation_disabled")
        elseif item_type == "bookmark" and not self.bookmarks_sync_enabled then
            result.deferred = result.deferred + 1
            result.skipped = result.skipped + 1
            addMetadataSkipReason(result, "bookmark_disabled")
        elseif safeDbValueCall(self.db, "pendingMetadataPayload", nil, context.file_hash, item_type, dedupe_key) then
            result.deferred = result.deferred + 1
            result.skipped = result.skipped + 1
            addMetadataSkipReason(result, "local_edit_pending")
        elseif is_pdf_bookmark and not pdf_page and payload.deleted ~= true then
            result.failed = result.failed + 1
            addMetadataFailureReason(result, "invalid_pdf_bookmark_page")
        elseif not changed and payload.deleted ~= true and is_pdf_bookmark and visible_pdf_source_available and visible_pdf_pages[pdf_page] then
            self:markRemoteMetadataItemApplied(context, item, "already_visible_page")
            result.skipped = result.skipped + 1
            addMetadataSkipReason(result, "already_visible_page")
            addUniquePage(result.skipped_duplicate_pages, skipped_duplicate_page_index, pdf_page)
        elseif remoteItemDeviceId(item) and self.device_id and remoteItemDeviceId(item) == safeToString(self.device_id) then
            self:markRemoteMetadataItemApplied(context, item, "skipped_same_device")
            result.skipped = result.skipped + 1
            addMetadataSkipReason(result, "same_device")
        elseif not changed and payload.deleted ~= true and not repair_missing_web_bookmark
            and safeDbBoolCall(self.db, "isRemoteMetadataItemApplied", context.file_hash, item_type, dedupe_key) then
            result.skipped = result.skipped + 1
            addMetadataSkipReason(result, "already_applied")
        else
            if not doc_settings_loaded then
                doc_settings_loaded = true
                if context.file_path and context.file_path ~= "" then
                    doc_settings, should_close = self:loadWritableDocSettings(context.file_path)
                end
            end
            if type(doc_settings) ~= "table" then
                result.failed = result.failed + 1
                result.reason = context.file_path and context.file_path ~= ""
                    and "doc_settings_unavailable" or "missing_file_path"
                if is_pdf_bookmark and pdf_page then
                    addUniquePage(result.failed_pages, failed_page_index, pdf_page)
                end
                addMetadataFailureReason(result, result.reason)
                self:logWarn("GrimmLink metadata pull cannot apply:", result.reason)
            else
                local ok_apply, applied, status, entry
                self._applying_remote_metadata = true
                if payload.deleted == true then
                    ok_apply, applied, status = pcall(self.applyRemoteMetadataDeletion, self, context, doc_settings, item)
                elseif repair_missing_web_bookmark then
                    ok_apply, applied, status, entry = pcall(
                        self.applyPulledPdfWebBookmark,
                        self,
                        context,
                        doc_settings,
                        item,
                        payload,
                        pdf_page
                    )
                else
                    ok_apply, applied, status, entry = pcall(self.applyPulledMetadataItem, self, doc_settings, item, context.file_hash)
                end
                self._applying_remote_metadata = nil
                if ok_apply and applied == true then
                    local normalized_status = safeToString(status)
                    if normalized_status == "already_in_docsettings"
                        or normalized_status == "already_at_location"
                        or normalized_status == "already_deleted"
                        or normalized_status:find("disabled", 1, true)
                        or normalized_status:find("skipped_", 1, true) then
                        result.skipped = result.skipped + 1
                        self:markRemoteMetadataItemApplied(context, item, status or "applied")
                        addMetadataSkipReason(result, normalized_status)
                    else
                        result.applied = result.applied + 1
                        result.changed = true
                        pending_applied[#pending_applied + 1] = { item = item, status = status or "applied", entry = entry }
                        if is_pdf_bookmark and pdf_page then
                            visible_pdf_pages[pdf_page] = true
                            addUniquePage(result.applied_pages, applied_page_index, pdf_page)
                        end
                    end
                else
                    result.failed = result.failed + 1
                    if is_pdf_bookmark and pdf_page then
                        addUniquePage(result.failed_pages, failed_page_index, pdf_page)
                    end
                    addMetadataFailureReason(result, status or applied or (not ok_apply and "apply_exception") or "apply_failed")
                    self:logWarn("GrimmLink metadata pull apply failed type=", item_type,
                        " dedupe=", shortPrefix(dedupe_key, 16), " reason=", safeToString(status or applied or ok_apply))
                end
            end
        end
    end

    if result.changed then
        local saved = type(tryFlushDocSettings) == "function" and tryFlushDocSettings(doc_settings)
        if saved then
            for _, pending in ipairs(pending_applied) do
                if not self:markRemoteMetadataItemApplied(context, pending.item, pending.status, pending.entry) then
                    result.failed = result.failed + 1
                    result.applied = result.applied - 1
                    result.reason = "metadata_history_write_failed"
                    addMetadataFailureReason(result, result.reason)
                end
            end
        else
            result.failed = result.failed + #pending_applied
            result.applied = result.applied - #pending_applied
            result.reason = "doc_settings_save_failed"
            addMetadataFailureReason(result, result.reason)
        end
    end
    if doc_settings and should_close and type(tryCloseDocSettings) == "function" then
        tryCloseDocSettings(doc_settings)
    end
    sortPages(result.remote_web_pages)
    sortPages(result.missing_web_pages)
    sortPages(result.applied_pages)
    sortPages(result.skipped_duplicate_pages)
    sortPages(result.failed_pages)
    return result
end

function Grimmlink:mergePulledMetadataItems(file_hash, book_id, items)
    local merged = 0
    if type(items) ~= "table" then
        return merged
    end

    for _, item in ipairs(items) do
        if type(item) == "table" and remoteItemDedupeKey(item) and item.type then
            if safeDbBoolCall(self.db, "markMetadataItemSynced", {
                file_hash = file_hash,
                book_id = item.bookId or book_id,
                item_type = normalizeRemoteMetadataType(item.type) or item.type,
                dedupe_key = remoteItemDedupeKey(item),
                server_id = item.id,
            }) then
                merged = merged + 1
            end
        end
    end

    return merged
end

local function metadataPullErrorMessage(code, response)
    local status = tonumber(code)
    local text = safeToString(response)
    local lowered = text:lower()
    if status == 401 then
        return _("Authentication failed. Check your GrimmLink username and password.")
    end
    if status == 403 then
        return _("Book not found or forbidden for this user.")
    end
    if status == 404 then
        if lowered:find("book", 1, true) or lowered:find("forbidden", 1, true) then
            return _("Book not found or forbidden for this user.")
        end
        return _("Server URL or metadata endpoint not found.")
    end
    if status == 400 or status == 422 then
        return _("The server rejected this book metadata request.")
    end
    if status and status >= 500 then
        return _("Grimmory server is unavailable.")
    end
    if lowered:find("malformed", 1, true) then
        return _("Malformed response from Grimmory.")
    end
    if status == nil then
        return _("Server unreachable. Check the URL and network connection.")
    end
    return T(_("Remote metadata pull failed: %1"), text ~= "" and text or ("HTTP " .. tostring(status)))
end

local function formatMetadataSkipReasons(reasons)
    if type(reasons) ~= "table" then
        return ""
    end
    local labels = {
        already_applied = _("already applied"),
        already_at_location = _("already present at this location"),
        already_in_docsettings = _("already present locally"),
        already_visible_page = _("already visible on this page"),
        annotation_disabled = _("annotation sync disabled"),
        bookmark_disabled = _("bookmark sync disabled"),
        malformed_payload = _("malformed item"),
        missing_dedupe_key = _("missing dedupe key"),
        rating_disabled = _("rating sync disabled"),
        same_device = _("from this device"),
        unspecified = _("unspecified"),
    }
    local parts = {}
    for reason, count in pairs(reasons) do
        local label = labels[reason]
        if not label and reason:find("unsupported_type:", 1, true) == 1 then
            local item_type = reason:sub(#"unsupported_type:" + 1)
            label = T(_("unsupported type %1"), item_type ~= "" and item_type or _("unknown"))
        end
        label = label or reason
        parts[#parts + 1] = T(_("%1 (%2)"), label, count)
    end
    table.sort(parts)
    return table.concat(parts, ", ")
end

local function formatMetadataFailureReasons(reasons)
    if type(reasons) ~= "table" then
        return ""
    end
    local labels = {
        apply_exception = _("apply exception"),
        apply_failed = _("apply failed"),
        doc_settings_unavailable = _("book settings unavailable"),
        invalid_annotation = _("invalid annotation or bookmark"),
        invalid_item = _("invalid item"),
        invalid_pdf_bookmark_page = _("invalid PDF bookmark page"),
        invalid_rating = _("invalid rating"),
        missing_file_hash = _("missing book hash"),
        missing_file_path = _("missing book path"),
        unsupported_item_type = _("unsupported item type"),
        unspecified = _("unspecified"),
    }
    local parts = {}
    for reason, count in pairs(reasons) do
        local label = labels[reason] or reason
        parts[#parts + 1] = T(_("%1 (%2)"), label, count)
    end
    table.sort(parts)
    return table.concat(parts, ", ")
end

local function newMetadataPullResult()
    return {
        pulled = 0,
        applied = 0,
        skipped = 0,
        failed = 0,
        cursor_saved = false,
        failed_reasons = {},
        remote_web_pages = {},
        visible_local_pages = {},
        missing_web_pages = {},
        applied_pages = {},
        skipped_duplicate_pages = {},
        failed_pages = {},
    }
end

local function formatMetadataPageList(pages)
    if type(pages) ~= "table" or #pages == 0 then
        return "[]"
    end
    local values = {}
    for _, page in ipairs(pages) do
        values[#values + 1] = tostring(page)
    end
    return "[" .. table.concat(values, ", ") .. "]"
end

function Grimmlink:closeMetadataPullProgress()
    if self._metadata_pull_progress_widget and UIManager then
        pcall(UIManager.close, UIManager, self._metadata_pull_progress_widget)
    end
    self._metadata_pull_progress_widget = nil
end

function Grimmlink:showMetadataPullProgress(stage, detail)
    if not UIManager or not InfoMessage then
        return
    end
    self:closeMetadataPullProgress()
    local lines = {
        _("Pulling remote metadata"),
        "",
        T(_("Step %1 of 3"), stage),
        detail or _("Please wait..."),
        "",
        _("Please wait. KOReader will remain responsive."),
    }
    local widget = InfoMessage:new{
        text = table.concat(lines, "\n"),
        timeout = 90,
    }
    self._metadata_pull_progress_widget = widget
    UIManager:show(widget)
    if type(UIManager.forceRePaint) == "function" then
        pcall(UIManager.forceRePaint, UIManager)
    end
end

function Grimmlink:showMetadataPullCompatibilityProgress()
    if not UIManager or not InfoMessage then
        return
    end
    self:closeMetadataPullProgress()
    local widget = InfoMessage:new{
        text = table.concat({
            _("Pulling remote metadata"),
            "",
            _("Please wait..."),
            _("Background HTTP tools are unavailable."),
            _("Using KOReader's built-in HTTP client; the UI may pause briefly."),
        }, "\n"),
        timeout = 90,
    }
    self._metadata_pull_progress_widget = widget
    UIManager:show(widget)
    if type(UIManager.forceRePaint) == "function" then
        pcall(UIManager.forceRePaint, UIManager)
    end
end

function Grimmlink:repairImportedNullMarkers(context)
    if not context or not context.file_path or context.file_path == "" then return true end
    local doc_settings, should_close = self:loadWritableDocSettings(context.file_path)
    if type(doc_settings) ~= "table" then return true end
    local active = self.ui and self.ui.doc_settings == doc_settings and self.ui.annotation
    local annotations = active and self.ui.annotation.annotations or tryReadSetting(doc_settings, "annotations")
    local changes = {}
    if type(annotations) == "table" then
        for _, entry in ipairs(annotations) do
            if type(entry) == "table" and entry.grimmlink_source == "remote" then
                for _, field in ipairs({ "note", "notes", "chapter", "text", "title", "datetime" }) do
                    local value = entry[field]
                    if type(value) == "string" and value:match("^function:%s*0[xX]%x+$") then
                        changes[#changes + 1] = { entry = entry, field = field, value = value }
                        entry[field] = field == "datetime" and os.date("%Y-%m-%d %H:%M:%S") or nil
                    end
                end
            end
        end
    end
    local saved = true
    if #changes > 0 then
        saved = tryWriteSetting(doc_settings, "annotations", annotations) and tryFlushDocSettings(doc_settings)
        if not saved then
            for _, change in ipairs(changes) do change.entry[change.field] = change.value end
            tryWriteSetting(doc_settings, "annotations", annotations)
        end
    end
    if should_close and type(tryCloseDocSettings) == "function" then tryCloseDocSettings(doc_settings) end
    return saved
end

function Grimmlink:processMetadataPullResponse(context, pull, code, silent, item_type)
    local result = newMetadataPullResult()
    if type(pull) ~= "table" then
        result.failed = 1
        result.reason = "malformed_response"
        if not silent then
            self:showMessage(_("Malformed response from Grimmory."), 4)
        end
        return result
    end
    if pull.ok == false then
        result.failed = 1
        result.reason = "request_failed"
        if not silent then
            self:showMessage(metadataPullErrorMessage(code, pull.message or pull.error), 4)
        end
        return result
    end
    if type(pull.items) ~= "table" then
        result.failed = 1
        result.reason = "malformed_response"
        if not silent then
            self:showMessage(_("Malformed response from Grimmory."), 4)
        end
        return result
    end

    if not self:repairImportedNullMarkers(context) then
        result.failed = 1
        result.reason = "doc_settings_save_failed"
        return result
    end
    local items = pull.items
    result.pulled = #items
    local apply_result = self:applyPulledMetadataItems(context, items)
    result.applied = apply_result.applied or 0
    result.skipped = apply_result.skipped or 0
    result.failed = apply_result.failed or 0
    result.deferred = apply_result.deferred or 0
    result.skipped_reasons = apply_result.skipped_reasons or {}
    result.failed_reasons = apply_result.failed_reasons or {}
    result.remote_web_pages = apply_result.remote_web_pages or {}
    result.visible_local_pages = apply_result.visible_local_pages or {}
    result.missing_web_pages = apply_result.missing_web_pages or {}
    result.applied_pages = apply_result.applied_pages or {}
    result.skipped_duplicate_pages = apply_result.skipped_duplicate_pages or {}
    result.failed_pages = apply_result.failed_pages or {}
    result.reason = apply_result.reason
    self._last_metadata_pull_result = result

    if result.failed == 0 and result.deferred == 0 and pull.nextCursor ~= nil and pull.nextCursor ~= "" then
        result.cursor_saved = self:saveMetadataCursor(
            context.file_hash,
            context.book_id,
            context.book_file_id,
            pull.nextCursor,
            item_type
        )
    end

    if not silent then
        if result.pulled == 0 then
            self:showMessage(_("No remote metadata for this book."), 3)
        else
            local message = T(
                _("Remote metadata pull succeeded\nApplied: %1\nSkipped: %2\nFailed: %3"),
                result.applied,
                result.skipped,
                result.failed
            )
            local skip_reasons = formatMetadataSkipReasons(result.skipped_reasons)
            if skip_reasons ~= "" then
                message = message .. "\n" .. T(_("Skipped reasons: %1"), skip_reasons)
            end
            local failed_reasons = formatMetadataFailureReasons(result.failed_reasons)
            if failed_reasons ~= "" then
                message = message .. "\n" .. T(_("Failed reasons: %1"), failed_reasons)
            end
            if isPdfMetadataContext(context)
                and (normalizeRemoteMetadataType(item_type) == "bookmark" or #result.remote_web_pages > 0) then
                message = message
                    .. "\nremote_web_pages: " .. formatMetadataPageList(result.remote_web_pages)
                    .. "\nvisible_local_pages: " .. formatMetadataPageList(result.visible_local_pages)
                    .. "\nmissing_web_pages: " .. formatMetadataPageList(result.missing_web_pages)
                    .. "\napplied_pages: " .. formatMetadataPageList(result.applied_pages)
                    .. "\nskipped_duplicate_pages: " .. formatMetadataPageList(result.skipped_duplicate_pages)
                    .. "\nfailed_pages: " .. formatMetadataPageList(result.failed_pages)
            end
            self:showMessage(message, 5)
        end
    end
    return result
end

function Grimmlink:pullRemoteMetadataForContext(context, silent, limit, item_type, request_api)
    local result = newMetadataPullResult()

    if not self.db or not self.metadata_sync_enabled then
        return result
    end
    if not context or (not context.book_id and isBlankMetadataValue(context.file_hash)) then
        return result
    end
    if context.file_hash and not self:isTrackingEnabledForContext(context) then
        return result
    end
    if not self:requireReady({ require_api = true, silent = silent }) then
        return result
    end
    if not self:isOnline() then
        result.failed = 1
        result.reason = "server_unreachable"
        if not silent then
            self:showMessage(_("Server unreachable. Check the URL and network connection."), 4)
        end
        return result
    end
    if not self:isApiReady({ "pullMetadata" }) then
        result.failed = 1
        result.reason = "api_unavailable"
        if not silent then
            self:showMessage(_("Metadata pull is unavailable in this GrimmLink build."), 4)
        end
        return result
    end
    if not self:refreshApiClient() then
        result.failed = 1
        result.reason = "api_unavailable"
        return result
    end

    local pull_since = self:getMetadataCursor(context.file_hash, context.book_id, context.book_file_id, item_type)
    local call_ok, ok_pull, response, code = pcall(
        (request_api or self.api).pullMetadata,
        request_api or self.api,
        context.book_id,
        context.file_hash,
        context.book_file_id,
        pull_since,
        limit or 100,
        item_type
    )
    if not call_ok then
        local request_exception = ok_pull
        ok_pull = false
        response = safeToString(request_exception or "metadata request exception")
        code = nil
    end
    if not ok_pull or type(response) ~= "table" then
        result.failed = 1
        result.reason = "request_failed"
        self:logWarn("GrimmLink metadata pull request failed:", tonumber(code) or "transport")
        if not silent then
            self:showMessage(metadataPullErrorMessage(code, response), 4)
        end
        return result
    end

    return self:processMetadataPullResponse(context, response, code, silent, item_type)
end


local function mergeMetadataContextFields(context, source)
    if type(source) ~= "table" then
        return
    end
    context.file_path = context.file_path or firstNonEmpty(
        source.file_path,
        source.filePath,
        source.path,
        source.file
    )
    context.file_hash = context.file_hash or firstNonEmpty(
        source.file_hash,
        source.fileHash,
        source.book_hash,
        source.bookHash,
        source.current_hash,
        source.currentHash
    )
    context.initial_hash = context.initial_hash or firstNonEmpty(
        source.initial_hash,
        source.initialHash
    )
    context.book_id = context.book_id or source.book_id or source.bookId
    context.book_file_id = context.book_file_id or source.book_file_id or source.bookFileId
    context.file_format = context.file_format or source.file_format or source.fileFormat
        or source.book_type or source.bookType
end

function Grimmlink:getMetadataFileBrowserPath()
    local ui = self.ui
    if type(ui) ~= "table" then
        return nil
    end
    local sources = {
        ui,
        ui.file_chooser,
        ui.file_dialog,
        ui.menu,
    }
    for _, source in ipairs(sources) do
        if type(source) == "table" then
            local path = firstNonEmpty(
                source.selected_file,
                source.selected_path,
                source.file,
                source.filepath
            )
            if path then
                return path
            end
        end
    end
    return nil
end

function Grimmlink:resolveMetadataPullContext()
    local context = {}
    local open_document = self.ui and self.ui.document or nil
    local open_path = open_document and firstNonEmpty(open_document.file, open_document.file_path, open_document.filePath) or nil

    if open_path then
        context.file_path = open_path
        mergeMetadataContextFields(context, open_document)
        if self.current_session and self.current_session.file_path == open_path then
            mergeMetadataContextFields(context, self.current_session)
        end
    elseif self.current_session then
        mergeMetadataContextFields(context, self.current_session)
    else
        local browser_path = self:getMetadataFileBrowserPath()
        if browser_path then
            context.file_path = browser_path
        end
    end

    if not context.file_path or context.file_path == "" then
        return nil
    end

    if self.ui and self.ui.doc_settings and type(tryReadSetting) == "function" then
        context.file_hash = context.file_hash
            or firstNonEmpty(
                tryReadSetting(self.ui.doc_settings, "bookHash"),
                tryReadSetting(self.ui.doc_settings, "currentHash"),
                tryReadSetting(self.ui.doc_settings, "fileHash")
            )
        context.initial_hash = context.initial_hash
            or firstNonEmpty(tryReadSetting(self.ui.doc_settings, "initialHash"))
    end

    local cached = nil
    if type(self.resolveBookByFilePath) == "function" then
        local ok_cached, value = pcall(self.resolveBookByFilePath, self, context.file_path)
        if ok_cached and type(value) == "table" then
            cached = value
        end
    end

    if not context.file_hash or context.file_hash == "" then
        if type(self.calculateBookHash) == "function" then
            local ok_hash, computed_hash = pcall(self.calculateBookHash, self, context.file_path)
            if ok_hash and computed_hash and computed_hash ~= "" then
                context.file_hash = computed_hash
            end
        end
    end
    if (not context.file_hash or context.file_hash == "") and cached then
        context.file_hash = firstNonEmpty(
            cached.file_hash,
            cached.fileHash,
            cached.book_hash,
            cached.bookHash,
            cached.current_hash,
            cached.currentHash
        )
    end
    if (not context.initial_hash or context.initial_hash == "") and cached then
        context.initial_hash = firstNonEmpty(cached.initial_hash, cached.initialHash)
    end
    if not context.file_hash or context.file_hash == "" then
        context.file_hash = context.initial_hash
    end

    if cached then
        context.book_id = context.book_id or cached.book_id or cached.bookId
        context.book_file_id = context.book_file_id or cached.book_file_id or cached.bookFileId
        context.file_format = context.file_format or cached.file_format or cached.fileFormat
    end

    if isBlankMetadataValue(context.file_hash) and not context.book_id then
        return nil
    end
    context.file_format = context.file_format
        or (type(self.getBookType) == "function" and self:getBookType(context.file_path))
        or "EPUB"
    return context
end

function Grimmlink:startRemoteMetadataPullAsync(context, limit, item_type, silent)
    local pending_result = newMetadataPullResult()
    pending_result.pending = true

    local function startCompatibilityFallback()
        pending_result.reason = "compatibility_fallback"
        self._metadata_pull_running = true
        self._metadata_pull_handle = nil
        if not silent then self:showMetadataPullCompatibilityProgress() end
        UIManager:scheduleIn(0.1, function()
            local pull_ok, pull_result = pcall(
                self.pullRemoteMetadataForContext,
                self,
                context,
                silent,
                limit,
                item_type
            )
            self._metadata_pull_running = false
            self._metadata_pull_handle = nil
            self:closeMetadataPullProgress()
            if not pull_ok then
                self:logWarn("GrimmLink compatibility metadata pull failed:", safeToString(pull_result))
                if not silent then self:showMessage(_("Remote metadata pull failed safely. Please try again."), 5) end
            end
        end)
        return pending_result
    end

    if self._metadata_pull_running then
        pending_result.reason = "already_running"
        if not silent then
            self:showMessage(_("A remote metadata pull is already in progress. Please wait."), 3)
        end
        return pending_result
    end
    if not UIManager or type(UIManager.scheduleIn) ~= "function" then
        pending_result.pending = false
        pending_result.failed = 1
        pending_result.reason = "background_ui_unavailable"
        if not silent then
            self:showMessage(_("Background metadata pull is unavailable in this KOReader build."), 4)
        end
        return pending_result
    end
    if not self:requireReady({ require_api = true, silent = silent }) then
        pending_result.pending = false
        pending_result.failed = 1
        pending_result.reason = "not_ready"
        return pending_result
    end
    if not self:isOnline() then
        pending_result.pending = false
        pending_result.failed = 1
        pending_result.reason = "server_unreachable"
        if not silent then
            self:showMessage(_("Server unreachable. Check the URL and network connection."), 4)
        end
        return pending_result
    end
    if not self:isApiReady({ "startAsyncMetadataPull", "pollAsyncMetadataPull" }) then
        pending_result.pending = false
        pending_result.failed = 1
        pending_result.reason = "background_api_unavailable"
        if not silent then
            self:showMessage(_("Safe background metadata pull is unavailable in this GrimmLink build."), 4)
        end
        return pending_result
    end
    if not self:refreshApiClient() then
        pending_result.pending = false
        pending_result.failed = 1
        pending_result.reason = "api_unavailable"
        return pending_result
    end
    -- Paired devices already have a signed route. The curl helper requires a legacy session.
    if self.api.device_token then return startCompatibilityFallback() end
    if not silent and type(self.api.isAsyncDownloadAvailable) == "function" then
        local available_ok, background_available = pcall(self.api.isAsyncDownloadAvailable, self.api)
        if available_ok and not background_available then
            return startCompatibilityFallback()
        end
    end

    local pull_since = self:getMetadataCursor(context.file_hash, context.book_id, context.book_file_id, item_type)
    local start_ok, handle, start_error = pcall(
        self.api.startAsyncMetadataPull,
        self.api,
        context.book_id,
        context.file_hash,
        context.book_file_id,
        pull_since,
        limit or 100,
        item_type,
        { timeout = 25 }
    )
    if not start_ok or not handle then
        local failure_reason = start_ok and start_error or handle
        local failure_text = safeToString(failure_reason) or ""
        self:logWarn("GrimmLink background metadata pull could not start:", failure_text)
        return startCompatibilityFallback()
    end

    self._metadata_pull_running = true
    self._metadata_pull_handle = handle
    self._metadata_pull_progress_stage = 1
    if not silent then
        self:showMetadataPullProgress(1, _("Connecting to Grimmory..."))
    end

    local function finish()
        self._metadata_pull_running = false
        self._metadata_pull_handle = nil
        self._metadata_pull_progress_stage = nil
        self:closeMetadataPullProgress()
    end

    local function failSafely(response, code, reason)
        finish()
        self:logWarn("GrimmLink background metadata pull failed:", tonumber(code) or "transport")
        if not silent then
            self:showMessage(metadataPullErrorMessage(code, response), 5)
        end
    end

    local poll
    poll = function()
        if not self._metadata_pull_running or self._metadata_pull_handle ~= handle then
            return
        end

        local poll_ok, status, response, code, details = pcall(
            self.api.pollAsyncMetadataPull,
            self.api,
            handle
        )
        if not poll_ok then
            failSafely(status, nil, "poll_exception")
            return
        end
        if status == "running" then
            local response_bytes = type(details) == "table" and tonumber(details.response_bytes) or 0
            if response_bytes > 0 and self._metadata_pull_progress_stage ~= 2 then
                self._metadata_pull_progress_stage = 2
                if not silent then
                    self:showMetadataPullProgress(2, _("Receiving metadata from Grimmory..."))
                end
            end
            UIManager:scheduleIn(0.25, poll)
            return
        end
        if status ~= "done" then
            if type(details) == "table" and details.transport_error then
                finish()
                startCompatibilityFallback()
                return
            end
            failSafely(response, code, status)
            return
        end

        local item_count = type(response) == "table" and type(response.items) == "table" and #response.items or 0
        self._metadata_pull_progress_stage = 3
        if not silent then
            self:showMetadataPullProgress(3, T(_("Applying %1 metadata items..."), item_count))
        end
        UIManager:scheduleIn(0.05, function()
            finish()
            local apply_ok, apply_result = pcall(
                self.processMetadataPullResponse,
                self,
                context,
                response,
                code,
                silent,
                item_type
            )
            if not apply_ok then
                self:logWarn("GrimmLink metadata pull apply exception:", safeToString(apply_result))
                if not silent then
                    self:showMessage(_("Remote metadata was received but could not be applied safely."), 5)
                end
            end
        end)
    end

    UIManager:scheduleIn(0.1, poll)
    return pending_result
end

function Grimmlink:pullRemoteMetadataNow(silent, limit, item_type)
    if not self.metadata_sync_enabled then
        if not silent then
            self:showMessage(_("Metadata sync is disabled"), 3)
        end
        return nil
    end
    local context = self:resolveMetadataPullContext()
    if not context then
        if not silent then
            self:showMessage(_("Please open a book first"), 3)
        end
        return {
            pulled = 0,
            applied = 0,
            skipped = 0,
            failed = 0,
            cursor_saved = false,
            reason = "no_book_context",
        }
    end
    if not self:isTrackingEnabledForContext(context) then
        if not silent then
            self:showTrackingDisabledMessage()
        end
        return nil
    end
    if not silent then
        return self:startRemoteMetadataPullAsync(context, limit, item_type)
    end
    return self:pullRemoteMetadataForContext(context, silent, limit, item_type)
end

function Grimmlink:pullRemoteMetadataForCurrentBook(silent, limit, item_type)
    if not self.metadata_sync_enabled then
        if not silent then
            self:showMessage(_("Metadata sync is disabled"), 3)
        end
        return nil
    end
    local context = self:resolveMetadataPullContext()
    if not context or (isBlankMetadataValue(context.file_hash) and not context.book_id) then
        if not silent then
            self:showMessage(_("Please open a book first"), 3)
        end
        return nil
    end
    if not self:isTrackingEnabledForContext(context) then
        if not silent then
            self:showTrackingDisabledMessage()
        end
        return nil
    end
    if not silent then
        return self:startRemoteMetadataPullAsync(context, limit, item_type, false)
    end
    return self:pullRemoteMetadataForContext(context, silent, limit, item_type)
end

function Grimmlink:handleMetadataRowRetry(row, reason)
    local max_retry = tonumber(self.metadata_retry_max) or DEFAULTS.metadata_retry_max
    local retry_count = tonumber(row.retry_count) or 0
    if retry_count >= max_retry then
        self:logWarn("GrimmLink metadata still pending after retry limit itemType=", row.item_type,
            " dedupe=", shortPrefix(row.dedupe_key, 16), " reason=", reason)
        return false
    end
    safeDbBoolCall(self.db, "incrementPendingMetadataRetry", row.id)
    return true
end

-- Older paired Adapters can echo a just-created bookmark with its notes
-- and color missing. Update only the confirmed keys in that same receipt.
local function submitMetadataWithDetails(api, payload, retries)
    local ok, response, code = api:submitMetadataBatch(payload, retries)
    local pull = ok and type(response) == "table" and response.pull
    local results = pull and response.push and response.push.results
    if not api.device_token or not results or type(pull.items) ~= "table"
        or not firstNonEmpty(pull.nextCursor) then return ok, response, code end

    local echoed, repair, count = {}, {}, 0
    for _, item in ipairs(pull.items) do
        local key = remoteItemDedupeKey(item)
        if key then echoed[key] = remoteItemPayload(item) end
    end
    local update = cloneForMetadata(payload)
    update.rating, update.since, update.cursor = nil, pull.nextCursor, pull.nextCursor
    for _, list in ipairs({"annotations", "bookmarks"}) do
        update[list] = nil
        local created = {}
        for _, result in ipairs(results[list] or {}) do
            if result.dedupeKey and tostring(result.status):lower() == "success" then
                created[result.dedupeKey] = true
            end
        end
        for _, sent in ipairs(payload[list] or {}) do
            local key = sent.dedupeKey
            local stored = created[key] and echoed[key]
            if stored and stored.deleted ~= true then
                local note, color = firstNonEmpty(sent.note, sent.notes), firstNonEmpty(sent.color)
                local saved_note, saved_color = firstNonEmpty(stored.note, stored.notes), firstNonEmpty(stored.color)
                if ((note and not saved_note) or (color and not saved_color))
                    and (not saved_note or saved_note == note or (not note and saved_note == sent.text))
                    and (not saved_color or saved_color == color)
                    and firstNonEmpty(sent.title, sent.text) == firstNonEmpty(stored.title, stored.text)
                    and tonumber(sent.page) == tonumber(stored.page) then
                    update[list] = update[list] or {}
                    table.insert(update[list], sent)
                    repair[key] = true
                    count = count + 1
                end
            end
        end
    end
    if count == 0 then return ok, response, code end

    local updated, reply, status = api:submitMetadataBatch(update, retries)
    if not updated or status == 202 then return updated, reply, status end
    local confirmed = type(reply) == "table" and reply.push and reply.push.results
    if not confirmed then return false, "missing_metadata_confirmation", status end
    local remaining = count
    for _, list in ipairs({"annotations", "bookmarks"}) do
        for _, result in ipairs(confirmed[list] or {}) do
            local state = tostring(result.status):lower()
            if repair[result.dedupeKey] == true and (state == "success" or state == "duplicate") then
                repair[result.dedupeKey] = "confirmed"
                remaining = remaining - 1
            end
        end
    end
    if remaining > 0 then return false, "metadata_details_pending", status end
    for i = #pull.items, 1, -1 do
        if repair[remoteItemDedupeKey(pull.items[i])] then table.remove(pull.items, i) end
    end
    return ok, response, code
end

function Grimmlink:syncPendingMetadata(silent, limit, manual, request_api)
    local synced = 0
    local failed = 0

    if not self.db or not self.metadata_sync_enabled then
        return synced, failed
    end
    if not self:requireReady({ require_api = true, silent = silent }) then
        return synced, failed
    end
    if not self:isOnline() then
        return synced, failed
    end
    if not self:isApiReady({ "submitMetadataBatch" }) then
        return synced, failed
    end
    if not self:refreshApiClient() then
        return synced, failed
    end

    local pending = safeDbValueCall(self.db, "getPendingMetadataItems", {}, limit or 100,
        self.rating_sync_enabled, self.annotations_sync_enabled, self.bookmarks_sync_enabled)
    if #pending == 0 then
        local context = self:resolveMetadataPullContext()
        if context and (context.file_hash or context.book_id or context.book_file_id)
            and self:isTrackingEnabledForContext(context) then
            local pull_result
            if request_api then
                if self._metadata_pull_running then return synced, failed end
                pull_result = self:pullRemoteMetadataForContext(context, true, limit, nil, request_api)
            else
                pull_result = self:startRemoteMetadataPullAsync(context, limit or 100, nil, true)
            end
            if pull_result and pull_result.failed and pull_result.failed > 0 then
                failed = failed + pull_result.failed
            end
        end
        return synced, failed
    end

    local groups = {}
    for _, row in ipairs(pending) do
        if self:isTrackingEnabled(row.file_hash, nil) then
            local should_consider = (row.item_type ~= "rating" or self.rating_sync_enabled)
                and (row.item_type ~= "annotation" or self.annotations_sync_enabled)
                and (row.item_type ~= "bookmark" or self.bookmarks_sync_enabled)
            if should_consider then
                local ok_payload, payload = pcall(json.decode, row.payload_json or "")
                if not ok_payload or type(payload) ~= "table" then
                    safeDbBoolCall(self.db, "deletePendingMetadataItem", row.id)
                    failed = failed + 1
                else
                    local key = table.concat({
                        safeToString(row.book_id or ""),
                        safeToString(row.file_hash or ""),
                        safeToString(row.book_file_id or ""),
                    }, "|")
                    if not groups[key] then
                        groups[key] = {
                            book_id = row.book_id,
                            book_hash = row.file_hash,
                            book_file_id = row.book_file_id,
                            file_format = payload.fileFormat or payload.bookType or "EPUB",
                            rows = {},
                            item_by_dedupe = {},
                            rating = nil,
                            older_ratings = {},
                            annotations = {},
                            bookmarks = {},
                        }
                    end
                    local group = groups[key]
                    group.pull_since = group.pull_since or self:getMetadataCursor(row.file_hash, row.book_id, row.book_file_id)
                    group.rows[#group.rows + 1] = row
                    group.item_by_dedupe[row.dedupe_key] = row

                    if row.item_type == "rating" then
                        if group.rating_row then
                            group.older_ratings[#group.older_ratings + 1] = group.rating_row
                        end
                        group.rating_row = row
                        group.rating = self:buildMetadataRatingPayload(row, payload)
                    elseif row.item_type == "annotation" then
                        group.annotations[#group.annotations + 1] = self:buildMetadataAnnotationPayload(row, payload)
                    elseif row.item_type == "bookmark" then
                        group.bookmarks[#group.bookmarks + 1] = self:buildMetadataBookmarkPayload(row, payload)
                    end
                end
            end
        end
    end

    -- A background request yields to KOReader. Its response only owns the
    -- revisions sent, never an edit made while the request was in flight.
    local function unchanged(row)
        if not request_api or not self.db.pendingMetadataPayload then return true end
        return self.db:pendingMetadataPayload(row.file_hash, row.item_type, row.dedupe_key) == row.payload_json
    end

    local function handleResult(group, item_result, fallback_item_type, processed_ids)
        if type(item_result) ~= "table" then
            return
        end
        local dedupe_key = item_result.dedupeKey
        local row = dedupe_key and group.item_by_dedupe[dedupe_key] or nil
        if not row then
            return
        end
        processed_ids[row.id] = true
        if not unchanged(row) then
            group.superseded = true
            return
        end
        local status = tostring(item_result.status or ""):lower()
        if status == "success" or status == "synced" or status == "duplicate" or status == "updated" or status == "created" then
            if not self:markMetadataRowSynced(row, item_result.serverId or item_result.id) then
                failed = failed + 1
                return
            end
            if fallback_item_type == "rating" then
                for _, older in ipairs(group.older_ratings) do
                    processed_ids[older.id] = true
                    safeDbBoolCall(self.db, "deletePendingMetadataItem", older.id, older.payload_json)
                end
            end
            synced = synced + 1
            return
        end
        if status == "invalid" then
            self:logWarn("GrimmLink metadata invalid dropped itemType=", fallback_item_type,
                " dedupe=", shortPrefix(dedupe_key, 16), " error=", safeToString(item_result.error))
            safeDbBoolCall(self.db, "deletePendingMetadataItem", row.id, row.payload_json)
            failed = failed + 1
            return
        end
        self:handleMetadataRowRetry(row, status ~= "" and status or "failed")
        failed = failed + 1
    end

    local api = request_api or self.api
    local retries = manual and (api.manual_retries or {}) or nil
    for _key, group in pairs(groups) do
        local has_payload_items = not (group.rating == nil and #group.annotations == 0 and #group.bookmarks == 0)
        if has_payload_items then
            local payload = self.api:buildMetadataBatchPayload(
                group.book_id,
                group.book_hash,
                group.book_file_id,
                group.file_format,
                self.device_name,
                self.device_id,
                group.rating,
                group.annotations,
                group.bookmarks,
                group.pull_since,
                limit or 100
            )

            if self.api.device_token then
                for _, row in ipairs(group.rows) do
                    payload.localRowId = math.max(payload.localRowId or 0, tonumber(row.id) or 0)
                end
            end
            local ok_submit, response, code = submitMetadataWithDetails(api, payload, retries)
            if code==202 and type(response)=="table" and response.status=="queued" then
                self._adapter_accepted=(self._adapter_accepted or 0)+#group.rows
                -- Keep local rows without spending the retry budget while the Adapter owns delivery.
                if not silent then self:showMessage(_("Metadata queued on Adapter"),2) end
            elseif not ok_submit or type(response) ~= "table" then
                for _, row in ipairs(group.rows) do
                    if unchanged(row) then
                        self:handleMetadataRowRetry(row, safeToString(response or code or "network_error"))
                        failed = failed + 1
                    end
                end
            else
                local processed_ids = {}
                local failed_before_group = failed
                local results = (type(response.push) == "table" and response.push.results) or response.results or {}
                if type(results.rating) == "table" then
                    handleResult(group, results.rating, "rating", processed_ids)
                end
                for _, item in ipairs(results.annotations or {}) do
                    handleResult(group, item, "annotation", processed_ids)
                end
                for _, item in ipairs(results.bookmarks or {}) do
                    handleResult(group, item, "bookmark", processed_ids)
                end

                -- Any item with no explicit result is treated as retryable failure.
                for _, row in ipairs(group.rows) do
                    if not processed_ids[row.id] then
                        if unchanged(row) then
                            self:handleMetadataRowRetry(row, "missing_result")
                            failed = failed + 1
                        else
                            group.superseded = true
                        end
                    end
                end

                local pull = type(response.pull) == "table" and response.pull or nil
                if not group.superseded and failed == failed_before_group and pull and pull.ok ~= false then
                    local pull_items = pull.items or {}
                    local has_apply_payload = false
                    for _, item in ipairs(pull_items) do
                        if remoteItemPayload(item) ~= nil then
                            has_apply_payload = true
                            break
                        end
                    end
                    local context = {
                        file_hash = group.book_hash,
                        book_id = group.book_id,
                        book_file_id = group.book_file_id,
                        file_format = group.file_format,
                    }
                    if not has_apply_payload then
                        self:mergePulledMetadataItems(group.book_hash, group.book_id, pull_items)
                        self:saveMetadataCursor(group.book_hash, group.book_id, group.book_file_id, pull.nextCursor)
                    else
                        local apply_result = self:applyPulledMetadataItems(context, pull_items)
                        if (apply_result.failed or 0) == 0 and (apply_result.deferred or 0) == 0 then
                            self:saveMetadataCursor(group.book_hash, group.book_id, group.book_file_id, pull.nextCursor)
                        elseif (apply_result.failed or 0) > 0 then
                            failed = failed + (apply_result.failed or 0)
                        end
                    end
                end
            end
        end
    end

    if not silent and (synced > 0 or failed > 0) then
        self:showMessage(T(_("Pending metadata sync\nSynced: %1\nFailed: %2"), synced, failed), 3)
    end
    return synced, failed
end

function Grimmlink:syncMetadataNow()
    local context = self:getCurrentDocumentContext()
    if context and not self:isTrackingEnabledForContext(context) then
        self:showTrackingDisabledMessage()
        return
    end

    if not self.metadata_sync_enabled then
        self:showMessage(_("Metadata sync is disabled"), 3)
        return
    end

    local pending_before = safeDbValueCall(self.db, "getPendingMetadataCount", 0)
    local queued_count = 0
    local queue_failed_count = 0
    local queued_result = self:extractAndQueueCurrentMetadata("manual-metadata-sync", context)
    if queued_result and type(queued_result.queued) == "table" then
        queued_count = tonumber(queued_result.queued.queued) or 0
        queue_failed_count = tonumber(queued_result.queued.failed) or 0
    end

    local pending_after_queue = safeDbValueCall(self.db, "getPendingMetadataCount", 0)
    if (tonumber(pending_after_queue) or 0) <= 0 then
        local skipped_synced_count = 0
        if queued_result and type(queued_result.queued) == "table" then
            skipped_synced_count = tonumber(queued_result.queued.skipped_synced) or 0
        end
        if skipped_synced_count > 0 then
            self:showMessage(T(
                _("No new metadata queued\nAlready marked synced: %1\nUse Force Metadata Re-upload if Grimmory/Web Reader is missing it."),
                skipped_synced_count
            ), 6)
        else
            self:showMessage(T(_("No metadata to sync\nQueue failed: %1"), queue_failed_count), 3)
        end
        return
    end

    if self:canRunAdapterTask() then
        return self:startPendingSync({ metadata_only = true, queue_failed = queue_failed_count })
    end
    self:showMessage(_("Syncing metadata..."), 2)
    local synced, failed = self:syncPendingMetadata(true)
    local pending_after_sync = safeDbValueCall(self.db, "getPendingMetadataCount", 0)
    self:showMessage(T(
        _("Metadata sync result\nQueued: %1\nQueue failed: %2\nSynced: %3\nFailed: %4\nPending: %5"),
        queued_count,
        queue_failed_count,
        synced or 0,
        failed or 0,
        pending_after_sync or pending_before or 0
    ), 4)
end

function Grimmlink:rebuildMetadataQueueForCurrentBook()
    if not self.db then
        self:showMessage(_("Database not available"), 3)
        return
    end
    local context = self:getMetadataExtractionContext()
    if not context or not context.file_hash then
        self:showMessage(_("No active document to rebuild metadata queue"), 3)
        return
    end
    if not self:isTrackingEnabledForContext(context) then
        self:showTrackingDisabledMessage()
        return
    end

    self:showConfirmAction(
        _("Rebuild metadata queue for current book?\nThis replaces local pending metadata rows for this file."),
        _("Rebuild Queue"),
        function()
            safeDbBoolCall(self.db, "deletePendingMetadataByFileHash", context.file_hash)
            local queued = self:extractAndQueueCurrentMetadata("rebuild-metadata-queue", context)
            if queued then
                local pending_count = safeDbValueCall(self.db, "getPendingMetadataCount", 0)
                self:showMessage(T(_("Metadata queue rebuilt for current book.\nPending metadata: %1"), pending_count), 4)
            else
                self:showMessage(_("Failed to rebuild metadata queue for current book"), 4)
            end
        end
    )
end

function Grimmlink:forceMetadataResyncForCurrentBook()
    if not self.db then
        self:showMessage(_("Database not available"), 3)
        return
    end
    local context = self:getMetadataExtractionContext()
    if not context or not context.file_hash then
        self:showMessage(_("No active document to force metadata resync"), 3)
        return
    end
    if not self:isTrackingEnabledForContext(context) then
        self:showTrackingDisabledMessage()
        return
    end

    self:showConfirmAction(
        _("Force metadata re-upload for current book?\nThis clears local synced-history for this file only."),
        _("Force Resync"),
        function()
            local cleared_synced = safeDbBoolCall(self.db, "clearSyncedMetadataHistoryForFileHash", context.file_hash)
            clearMetadataCursorSetting(self.db, self:metadataCursorKey(context.file_hash, nil, nil, "last-rating"))
            local cleared_pending = safeDbBoolCall(self.db, "deletePendingMetadataByFileHash", context.file_hash)
            local queued = self:extractAndQueueCurrentMetadata("force-metadata-resync", context)
            if queued and (cleared_synced or cleared_pending) then
                self:syncPendingMetadata(false)
                self:showMessage(_("Forced metadata resync queued for current book"), 4)
            elseif queued then
                self:syncPendingMetadata(false)
                self:showMessage(_("Metadata resync queued (history clear partially unavailable)"), 4)
            else
                self:showMessage(_("Failed to queue forced metadata resync"), 4)
            end
        end
    )
end

function Grimmlink:resetMetadataPullCursorForCurrentBook()
    if not self.db then
        self:showMessage(_("Database not available"), 3)
        return false
    end
    local context = self:resolveMetadataPullContext()
    if not context or (not context.file_hash and not context.book_id and not context.book_file_id) then
        self:showMessage(_("Please open a book first"), 3)
        return false
    end
    local keys = {
        self:metadataCursorKey(context.file_hash, context.book_id, context.book_file_id),
        self:metadataCursorKey(context.file_hash, context.book_id, context.book_file_id, "rating"),
        self:metadataCursorKey(context.file_hash, context.book_id, context.book_file_id, "annotation"),
        self:metadataCursorKey(context.file_hash, context.book_id, context.book_file_id, "bookmark"),
    }
    if not keys[1] then
        self:showMessage(_("Metadata cursor key unavailable"), 3)
        return false
    end
    local cleared = true
    for _, key in ipairs(keys) do
        local key_cleared = false
        if type(self.db.deletePluginSetting) == "function" then
            key_cleared = safeDbBoolCall(self.db, "deletePluginSetting", key)
        else
            key_cleared = safeDbBoolCall(self.db, "savePluginSetting", key, "")
        end
        cleared = key_cleared and cleared
    end
    if cleared and context.file_hash and type(self.db.clearRemoteMetadataAppliedForFileHash) == "function" then
        safeDbBoolCall(self.db, "clearRemoteMetadataAppliedForFileHash", context.file_hash)
    end
    self:showMessage(cleared and _("Metadata pull cursor reset for current book") or _("Failed to reset metadata pull cursor"), 3)
    return cleared
end

end

return M
