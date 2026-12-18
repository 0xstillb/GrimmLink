package.path = table.concat({
    "./?.lua",
    "./?/init.lua",
    "./test/?.lua",
    package.path,
}, ";")

package.preload["gettext"] = function()
    return function(text)
        return text
    end
end

package.loaded["grimmlink_menu_actions"] = nil
local menu_actions = require("grimmlink_menu_actions").new()

local function findMenuItem(items, expected_text)
    for _, item in ipairs(items or {}) do
        if item.text == expected_text then
            return item
        end
    end
    return nil
end

describe("grimmlink_menu_actions", function()
    it("only offers file manager actions that work without an open book", function()
        local plugin = {
            showMessage = function() end,
            syncThisBookFromPath = function() end,
            toggleTrackingByPath = function() end,
            matchBookByPath = function() end,
            showBookDebugInfoByPath = function() end,
        }

        local items = menu_actions:buildFileManagerActionItems(plugin, function()
            return "/books/title.epub"
        end)
        local labels = {}
        for _, item in ipairs(items) do
            labels[#labels + 1] = item.text
        end

        assert.are.same({
            "GrimmLink: Toggle Tracking",
            "GrimmLink: Match Book",
            "GrimmLink: Show Debug Info",
        }, labels)
    end)

    it("builds status items and includes load errors when present", function()
        local messages = {}
        local plugin = { showMessage = function(_, text) messages[#messages+1] = text end }
        local items = menu_actions:buildStatusItems(plugin, { "a", "b" })
        assert.are.equal(5, #items)
        assert.are.equal("Show About", items[1].text)
        assert.are.equal("Database Status", items[2].text)
        assert.are.equal("Export GrimmLink Debug Info", items[3].text)
        assert.are.equal("Export Local Diagnostics Bundle", items[4].text)
        assert.are.equal("Load Errors", items[5].text)
        items[5].callback()
        assert.same({"a\nb"}, messages)
        assert.are.equal(4, #menu_actions:buildStatusItems(plugin, {}))
    end)

    it("detects reader book context with an id or a hash", function()
        local plugin = {}
        assert.is_false(menu_actions:isReaderBookContext(plugin))
        plugin.current_session = { file_path = "/book.epub" }
        assert.is_false(menu_actions:isReaderBookContext(plugin))
        plugin.current_session.book_id = 10
        assert.is_true(menu_actions:isReaderBookContext(plugin))
        plugin.current_session = { file_hash = "hash", file_path = "/book.epub" }
        assert.is_true(menu_actions:isReaderBookContext(plugin))
    end)

    it("routes book actions including bookmark-only pulls and metadata repairs", function()
        local calls = {}
        local plugin = setmetatable({metadata_sync_enabled = true, adapterFeatures = function() return {} end}, {
            __index = function(_, name)
                return function(_, ...) calls[#calls + 1] = {name, ...} end
            end,
        })
        local function visit(group)
            for _, item in ipairs(group.sub_item_table) do
                if item.enabled_func then assert.is_true(item.enabled_func()) end
                if item.sub_item_table then visit(item) else item.callback() end
            end
        end
        plugin.current_session = {file_path="/demo.epub"}
        local book = menu_actions:buildBookItem(plugin)
        visit(book)
        assert.same({
            {"syncThisBookFromPath", "/demo.epub"}, {"showProgressHistory"},
            {"showReadingCompletionMenu"}, {"showManualReadStatusMenu"},
            {"showMetadataPreview"}, {"pullRemoteMetadataNow", false, 100, "bookmark"},
            {"pullRemoteMetadataForCurrentBook", false, 100}, {"syncMetadataNow"},
            {"rebuildMetadataQueueForCurrentBook"}, {"forceMetadataResyncForCurrentBook"},
            {"resetMetadataPullCursorForCurrentBook"}, {"rematchCurrentBook"},
        }, calls)
        plugin.metadata_sync_enabled = false
        local notes = findMenuItem(book.sub_item_table, "Notes & Bookmarks")
        assert.is_false(findMenuItem(notes.sub_item_table, "Pull Web Bookmarks").enabled_func())
    end)

    it("keeps queue deletion behind confirmation handlers and exports in diagnostics", function()
        local calls = {}
        local plugin = setmetatable({}, { __index = function(_, name)
            return function() calls[#calls+1] = name end
        end })
        local maintenance = menu_actions:buildMaintenanceItem(plugin).sub_item_table
        assert.is_not_nil(findMenuItem(maintenance, "Import KOReader Reading History"))
        assert.is_nil(findMenuItem(maintenance, "Export Local Diagnostics Bundle"))
        local function visit(group)
            for _, item in ipairs(group.sub_item_table) do
                if item.sub_item_table then visit(item) else item.callback() end
            end
        end
        visit(findMenuItem(maintenance, "Cleanup"))
        assert.are.equal(13, #calls)
        for _, name in ipairs(calls) do assert.matches("WithConfirm$", name) end
    end)
end)
