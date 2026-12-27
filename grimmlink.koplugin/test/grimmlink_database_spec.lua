local stubs = require("test.helpers.stub_koreader")
local restore_stubs = stubs.install()

local original_sqlite = package.preload["lua-ljsqlite3/init"]
package.preload["lua-ljsqlite3/init"] = function()
    return {
        OK = 0,
        DONE = 101,
        open = function()
            return nil
        end,
    }
end

package.preload["grimmlink_database"] = nil
package.loaded["grimmlink_database"] = nil
local Database = require("grimmlink_database")

package.preload["lua-ljsqlite3/init"] = original_sqlite
restore_stubs()

describe("GrimmLink database helpers", function()
    it("repairs the schema before retrying plugin setting writes", function()
        local repaired = false
        local prepare_calls = 0
        local fake_stmt = {
            bind = function() end,
            step = function()
                return 101
            end,
            close = function() end,
        }

        local db = setmetatable({
            conn = {
                prepare = function(_, sql)
                    prepare_calls = prepare_calls + 1
                    if sql:find("INSERT INTO plugin_settings", 1, true) and not repaired then
                        return nil
                    end
                    return fake_stmt
                end,
                exec = function()
                    return 0
                end,
                errmsg = function()
                    return "no such table: plugin_settings"
                end,
            },
            repairSchema = function()
                repaired = true
                return true
            end,
        }, { __index = Database })

        assert.is_true(db:savePluginSetting("enabled", true))
        assert.is_true(repaired)
        assert.are.equal(2, prepare_calls)
    end)

    it("applies metadata table migration during schema repair", function()
        local executed_sql = {}
        local pragma_stmt = {
            rows = function()
                local done = false
                return function()
                    if done then return nil end
                    done = true
                    return { 1, "remote_series_name" }
                end
            end,
            close = function() end,
        }

        local db = setmetatable({
            conn = {
                exec = function(_, sql)
                    executed_sql[#executed_sql + 1] = sql
                    return 0
                end,
                prepare = function(_, sql)
                    if sql == "PRAGMA table_info(shelf_sync_map)" then
                        return pragma_stmt
                    end
                    return nil
                end,
                errmsg = function()
                    return "ok"
                end,
            },
        }, { __index = Database })

        assert.is_true(db:repairSchema())
        local joined = table.concat(executed_sql, "\n")
        assert.is_true(joined:find("pending_metadata_items", 1, true) ~= nil)
        assert.is_true(joined:find("synced_metadata_items", 1, true) ~= nil)
        assert.is_true(joined:find("book_tracking_state", 1, true) ~= nil)
        assert.is_true(joined:find("historical_import_sessions", 1, true) ~= nil)
        assert.is_true(joined:find("DELETE FROM pending_progress WHERE kind <> 'native'", 1, true) ~= nil)
    end)

    it("returns false when shelf sync schema migration fails", function()
        local series_migration_called = false
        local db = setmetatable({
            conn = {
                exec = function()
                    return 0
                end,
                errmsg = function()
                    return "migration failed"
                end,
            },
            _migrateMetadataSyncTables = function() end,
            _migrateBookTrackingState = function() end,
            _migrateShelfSyncV2 = function()
                return false
            end,
            _migrateShelfSyncSeriesColumns = function()
                series_migration_called = true
            end,
        }, { __index = Database })

        assert.is_false(db:repairSchema())
        assert.is_false(series_migration_called)
    end)

    it("supports metadata queue helpers", function()
        local pending_rows = {}
        local synced_rows = {}
        local last_bind = {}

        local function stmtFor(sql)
            local stmt = {}
            function stmt:bind(...)
                last_bind[sql] = { ... }
            end
            function stmt:step()
                if sql:find("INSERT INTO pending_metadata_items", 1, true) then
                    local args = last_bind[sql]
                    pending_rows[1] = {
                        file_hash = args[1],
                        book_id = args[2],
                        book_file_id = args[3],
                        item_type = args[4],
                        dedupe_key = args[5],
                        payload_json = args[6],
                    }
                elseif sql:find("INSERT INTO synced_metadata_items", 1, true) then
                    local args = last_bind[sql]
                    synced_rows[1] = {
                        file_hash = args[1],
                        book_id = args[2],
                        item_type = args[3],
                        dedupe_key = args[4],
                    }
                elseif sql:find("DELETE FROM pending_metadata_items", 1, true) then
                    local args = last_bind[sql]
                    if not sql:find("dedupe_key <>", 1, true) or pending_rows[1].dedupe_key ~= args[2] then
                        pending_rows = {}
                    end
                elseif sql:find("DELETE FROM synced_metadata_items", 1, true) then
                    synced_rows = {}
                end
                return 101
            end
            function stmt:rows()
                local emitted = false
                return function()
                    if emitted then return nil end
                    emitted = true
                    if sql:find("SELECT 1 FROM synced_metadata_items", 1, true) then
                        local args = last_bind[sql] or {}
                        if synced_rows[1]
                            and synced_rows[1].file_hash == args[1]
                            and synced_rows[1].item_type == args[2]
                            and synced_rows[1].dedupe_key == args[3] then
                            return { 1 }
                        end
                        return nil
                    end
                    if sql:find("SELECT COUNT%(%*%) FROM pending_metadata_items") then
                        return { #pending_rows }
                    end
                    if sql:find("SELECT id, file_hash, book_id, book_file_id, item_type, dedupe_key", 1, true) then
                        if pending_rows[1] then
                            return {
                                1,
                                pending_rows[1].file_hash,
                                pending_rows[1].book_id,
                                pending_rows[1].book_file_id,
                                pending_rows[1].item_type,
                                pending_rows[1].dedupe_key,
                                pending_rows[1].payload_json,
                                0,
                                nil,
                                os.time(),
                                os.time(),
                            }
                        end
                        return nil
                    end
                    return nil
                end
            end
            function stmt:close() end
            return stmt
        end

        local db = setmetatable({
            conn = {
                prepare = function(_, sql)
                    return stmtFor(sql)
                end,
                exec = function()
                    return 0
                end,
            },
        }, { __index = Database })

        assert.is_true(db:upsertPendingMetadataItem({
            file_hash = "hash-1",
            book_id = 12,
            book_file_id = 34,
            item_type = "rating",
            dedupe_key = "hash-1:rating:5",
            payload_json = "{\"rating\":5}",
        }))
        local rows = db:getPendingMetadataItems(10)
        assert.are.equal(1, #rows)
        assert.are.equal("hash-1:rating:5", rows[1].dedupe_key)
        assert.are.equal(1, db:getPendingMetadataCount())

        assert.is_true(db:markMetadataItemSynced({
            file_hash = "hash-1",
            book_id = 12,
            item_type = "rating",
            dedupe_key = "hash-1:rating:5",
        }))
        assert.is_true(db:isMetadataItemSynced("hash-1", "rating", "hash-1:rating:5"))
        assert.is_true(db:deletePendingMetadataItem(1))
        assert.is_true(db:deleteAllPendingMetadata())
        assert.is_true(db:deletePendingMetadataByFileHash("hash-1"))
        assert.is_true(db:clearSyncedMetadataHistory())
        assert.is_true(db:clearSyncedMetadataHistoryForFileHash("hash-1"))
    end)

    it("stores and reads only native pending progress", function()
        local prepared_sql = {}
        local bound_values = {}

        local function stmtFor(sql)
            prepared_sql[#prepared_sql + 1] = sql
            local stmt = {}
            function stmt:bind(...)
                bound_values[sql] = { ... }
            end
            function stmt:step()
                return 101
            end
            function stmt:rows()
                local emitted = false
                return function()
                    if emitted then return nil end
                    emitted = true
                    return { 1, "hash-1", "{\"percentage\":42}", 0, 100, nil }
                end
            end
            function stmt:close() end
            return stmt
        end

        local db = setmetatable({
            conn = {
                prepare = function(_, sql)
                    return stmtFor(sql)
                end,
            },
        }, { __index = Database })

        assert.is_true(db:upsertPendingProgress("hash-1", "{\"percentage\":42}"))
        local rows = db:getPendingProgress(10)
        assert.is_true(db:deletePendingProgress(1, rows[1].payload_json))
        assert.are.equal("SELECT changes()",prepared_sql[#prepared_sql])
        local deletion = prepared_sql[#prepared_sql-1]
        assert.is_truthy(deletion:find("AND payload_json = ? AND paused = 0", 1, true))
        assert.are.same({1,rows[1].payload_json}, bound_values[deletion])
        assert.is_true(db:pausePendingProgress(1, "hash-1"))
        local pause = prepared_sql[#prepared_sql]
        assert.is_truthy(pause:find("SET paused = 1 WHERE id = ? AND file_hash = ?", 1, true))
        assert.is_nil(pause:find("payload_json", 1, true))
        assert.are.same({1,"hash-1"}, bound_values[pause])
        local held = db:getPausedProgress("hash-1")
        local lookup = prepared_sql[#prepared_sql]
        assert.is_truthy(lookup:find("file_hash = ? AND kind = 'native' AND paused = 1", 1, true))
        assert.are.same({"hash-1"}, bound_values[lookup])
        assert.is_true(db:deletePendingProgress(held.id, held.payload_json, held.file_hash))
        local resume = prepared_sql[#prepared_sql - 1]
        assert.is_truthy(resume:find("id = ? AND payload_json = ? AND paused = 1 AND file_hash = ? AND kind = 'native'", 1, true))
        assert.are.same({1,held.payload_json,"hash-1"}, bound_values[resume])
        assert.are.equal("SELECT changes()", prepared_sql[#prepared_sql])

        local joined = table.concat(prepared_sql, "\n")
        assert.is_true(joined:find("VALUES (?, 'native', ?, 0, ?, NULL, ?)", 1, true) ~= nil)
        assert.is_truthy(joined:find("MAX(pending_progress.paused, excluded.paused)", 1, true))
        assert.is_truthy(joined:find("AND paused = 0", 1, true))
        assert.is_true(joined:find("WHERE kind = 'native'", 1, true) ~= nil)
        assert.are.equal("hash-1", rows[1].file_hash)
        assert.are.equal("{\"percentage\":42}", rows[1].payload_json)

        local insert_sql
        for sql in pairs(bound_values) do
            if sql:find("INSERT INTO pending_progress", 1, true) then
                insert_sql = sql
                break
            end
        end
        assert.is_not_nil(insert_sql)
        assert.are.same({ "hash-1", "{\"percentage\":42}" }, {
            bound_values[insert_sql][1],
            bound_values[insert_sql][2],
        })
    end)

    it("supports shelf maintenance counters and clear helpers", function()
        local executed_sql = {}
        local function stmtFor(sql)
            local stmt = {}
            function stmt:bind() end
            function stmt:step()
                return 101
            end
            function stmt:rows()
                local emitted = false
                return function()
                    if emitted then return nil end
                    emitted = true
                    if sql:find("COUNT%(%*%) FROM pending_shelf_removals") then
                        return { 3 }
                    end
                    if sql:find("COUNT%(%*%) FROM shelf_sync_tombstones") then
                        return { 5 }
                    end
                    if sql:find("COUNT%(%*%) FROM synced_metadata_items") then
                        return { 7 }
                    end
                    return { 0 }
                end
            end
            function stmt:close() end
            return stmt
        end

        local db = setmetatable({
            conn = {
                prepare = function(_, sql)
                    return stmtFor(sql)
                end,
                exec = function(_, sql)
                    executed_sql[#executed_sql + 1] = sql
                    return 0
                end,
            },
        }, { __index = Database })

        assert.are.equal(3, db:getPendingShelfRemovalCount())
        assert.are.equal(5, db:getShelfTombstoneCount())
        assert.are.equal(7, db:getSyncedMetadataCount())
        assert.is_true(db:clearPendingShelfRemovals())
        assert.is_true(db:clearShelfTombstones())
        assert.is_true(db:deleteAllPendingSessions())
        assert.is_true(table.concat(executed_sql, "\n"):find("DELETE FROM pending_shelf_removals", 1, true) ~= nil)
        assert.is_true(table.concat(executed_sql, "\n"):find("DELETE FROM shelf_sync_tombstones", 1, true) ~= nil)
        assert.is_true(table.concat(executed_sql, "\n"):find("DELETE FROM pending_sessions", 1, true) ~= nil)
    end)

    it("supports legacy pending shelf removals tables without shelf_type", function()
        local bound_values = {}
        local prepare_calls = {}

        local function stmtFor(sql)
            local stmt = {}
            function stmt:bind(...)
                bound_values[sql] = { ... }
            end
            function stmt:step()
                return 101
            end
            function stmt:rows()
                if sql == "PRAGMA table_info(pending_shelf_removals)" then
                    local rows = {
                        { 1, "id" },
                        { 2, "book_id" },
                        { 3, "shelf_id" },
                        { 4, "local_path" },
                        { 5, "delete_sdr" },
                        { 6, "retry_count" },
                        { 7, "last_retry_at" },
                        { 8, "created_at" },
                        { 9, "updated_at" },
                    }
                    local index = 0
                    return function()
                        index = index + 1
                        return rows[index]
                    end
                end
                if sql:find("SELECT id, book_id, shelf_id, local_path", 1, true) then
                    local emitted = false
                    return function()
                        if emitted then return nil end
                        emitted = true
                        return { 7, 42, 9, "/books/legacy.epub", 1, 2, 100, 200, 300 }
                    end
                end
                return function()
                    return nil
                end
            end
            function stmt:close() end
            return stmt
        end

        local db = setmetatable({
            conn = {
                prepare = function(_, sql)
                    prepare_calls[#prepare_calls + 1] = sql
                    return stmtFor(sql)
                end,
                exec = function()
                    return 0
                end,
            },
        }, { __index = Database })

        local rows = db:getPendingShelfRemovals(9, "regular")
        assert.are.equal(1, #rows)
        assert.are.equal("regular", rows[1].shelf_type)
        assert.are.equal("/books/legacy.epub", rows[1].local_path)
        assert.same({ 9 }, bound_values["SELECT id, book_id, shelf_id, local_path, delete_sdr, retry_count, last_retry_at, created_at, updated_at FROM pending_shelf_removals WHERE shelf_id = ? ORDER BY created_at ASC"])
        assert.same({}, db:getPendingShelfRemovals(9, "magic"))

        assert.is_true(db:upsertPendingShelfRemoval({
            book_id = 42,
            shelf_id = 9,
            shelf_type = "regular",
            local_path = "/books/legacy.epub",
            delete_sdr = true,
        }))
        local legacy_insert_sql = [[
            INSERT INTO pending_shelf_removals (book_id, shelf_id, local_path, delete_sdr, retry_count, last_retry_at, created_at, updated_at)
            VALUES (?, ?, ?, ?, 0, NULL, ?, ?)
            ON CONFLICT(book_id, shelf_id) DO UPDATE SET
                local_path = excluded.local_path,
                delete_sdr = excluded.delete_sdr,
                retry_count = 0,
                last_retry_at = NULL,
                updated_at = excluded.updated_at
        ]]
        assert.are.equal(42, bound_values[legacy_insert_sql][1])
        assert.are.equal(9, bound_values[legacy_insert_sql][2])
        assert.are.equal("/books/legacy.epub", bound_values[legacy_insert_sql][3])
        assert.are.equal(1, bound_values[legacy_insert_sql][4])

        assert.is_true(db:incrementPendingShelfRemovalRetryCount(42, 9, "regular"))
        assert.are.equal(42, bound_values["UPDATE pending_shelf_removals SET retry_count = retry_count + 1, last_retry_at = ?, updated_at = ? WHERE book_id = ? AND shelf_id = ?"][3])
        assert.are.equal(9, bound_values["UPDATE pending_shelf_removals SET retry_count = retry_count + 1, last_retry_at = ?, updated_at = ? WHERE book_id = ? AND shelf_id = ?"][4])

        assert.is_true(db:deletePendingShelfRemoval(42, 9, "regular"))
        assert.same({ 42, 9 }, bound_values["DELETE FROM pending_shelf_removals WHERE book_id = ? AND shelf_id = ?"])
    end)

    it("supports per-book tracking helpers", function()
        local tracking_rows = {}
        local last_bind = {}

        local function stmtFor(sql)
            local stmt = {}
            function stmt:bind(...)
                last_bind[sql] = { ... }
            end
            function stmt:step()
                if sql:find("INSERT INTO book_tracking_state", 1, true) then
                    local args = last_bind[sql]
                    tracking_rows[1] = {
                        file_hash = args[1],
                        file_path = args[2],
                        tracking_enabled = tonumber(args[3]) == 1,
                    }
                end
                return 101
            end
            function stmt:rows()
                local emitted = false
                return function()
                    if emitted then return nil end
                    emitted = true
                    if sql:find("FROM book_tracking_state", 1, true) then
                        if tracking_rows[1] then
                            return {
                                1,
                                tracking_rows[1].file_hash,
                                tracking_rows[1].file_path,
                                tracking_rows[1].tracking_enabled and 1 or 0,
                                os.time(),
                                os.time(),
                            }
                        end
                        return nil
                    end
                    return nil
                end
            end
            function stmt:close() end
            return stmt
        end

        local db = setmetatable({
            conn = {
                prepare = function(_, sql)
                    return stmtFor(sql)
                end,
                exec = function()
                    return 0
                end,
            },
        }, { __index = Database })

        assert.is_true(db:isTrackingEnabled("hash-1", "/book.epub"))
        assert.is_true(db:setTrackingEnabled("hash-1", "/book.epub", false))
        assert.is_false(db:isTrackingEnabled("hash-1", "/book.epub"))
        local toggled = db:toggleTracking("hash-1", "/book.epub")
        assert.is_true(toggled)
        assert.is_true(db:isTrackingEnabled("hash-1", "/book.epub"))
    end)

    it("tracks imported historical sessions for local dedupe", function()
        local historical_rows = {}
        local last_bind = {}

        local function makeKey(args)
            return table.concat({
                tostring(args[1] or ""),
                tostring(args[2] or ""),
                tostring(args[3] or ""),
                tostring(args[4] or ""),
            }, "|")
        end

        local function stmtFor(sql)
            local stmt = {}
            function stmt:bind(...)
                last_bind[sql] = { ... }
            end
            function stmt:step()
                if sql:find("INSERT INTO historical_import_sessions", 1, true) then
                    historical_rows[makeKey(last_bind[sql] or {})] = true
                elseif sql:find("DELETE FROM historical_import_sessions", 1, true) then
                    historical_rows = {}
                end
                return 101
            end
            function stmt:rows()
                local emitted = false
                return function()
                    if emitted then return nil end
                    emitted = true
                    if sql:find("SELECT 1", 1, true) and sql:find("historical_import_sessions", 1, true) then
                        if historical_rows[makeKey(last_bind[sql] or {})] then
                            return { 1 }
                        end
                        return nil
                    end
                    if sql:find("COUNT%(%*%) FROM historical_import_sessions") then
                        local count = 0
                        for _ in pairs(historical_rows) do
                            count = count + 1
                        end
                        return { count }
                    end
                    return nil
                end
            end
            function stmt:close() end
            return stmt
        end

        local db = setmetatable({
            conn = {
                prepare = function(_, sql)
                    return stmtFor(sql)
                end,
                exec = function(_, sql)
                    if type(sql) == "string" and sql:find("DELETE FROM historical_import_sessions", 1, true) then
                        historical_rows = {}
                    end
                    return 0
                end,
            },
        }, { __index = Database })

        assert.is_false(db:isHistoricalSessionImported("hash-1", "2026-06-02T00:00:00Z", "2026-06-02T00:10:00Z", "device-1"))
        assert.is_true(db:markHistoricalSessionImported("hash-1", "2026-06-02T00:00:00Z", "2026-06-02T00:10:00Z", "device-1"))
        assert.is_true(db:isHistoricalSessionImported("hash-1", "2026-06-02T00:00:00Z", "2026-06-02T00:10:00Z", "device-1"))
        assert.are.equal(1, db:getHistoricalImportCount())
        assert.is_true(db:clearHistoricalImportHistory())
        assert.are.equal(0, db:getHistoricalImportCount())
    end)

    it("supports magic-only shelf classification and local_path updates", function()
        local bound_values = {}
        local updated_path = nil

        local function stmtFor(sql)
            local stmt = {}
            function stmt:bind(...)
                bound_values[sql] = { ... }
            end
            function stmt:step()
                if sql:find("UPDATE shelf_sync_map", 1, true) then
                    local args = bound_values[sql] or {}
                    updated_path = args[1]
                end
                return 101
            end
            function stmt:rows()
                local emitted = false
                return function()
                    if emitted then return nil end
                    emitted = true
                    if sql:find("WHERE book_id = %?", 1, false) and sql:find("shelf_type = 'regular'", 1, true) then
                        return { 1 }
                    end
                    if sql:find("SUM%(", 1, false) then
                        return { 1, 0 }
                    end
                    if sql:find("WHERE shelf_type = 'magic'", 1, true) and sql:find("book_id NOT IN", 1, true) then
                        return {
                            10,
                            77,
                            5,
                            "magic",
                            "Title.epub",
                            "Magic Title",
                            "Author",
                            "EPUB",
                            128,
                            nil,
                            nil,
                            "/shared/Title.epub",
                            os.time(),
                            os.time(),
                            1,
                            os.time(),
                            os.time(),
                        }
                    end
                    return nil
                end
            end
            function stmt:close() end
            return stmt
        end

        local db = setmetatable({
            conn = {
                prepare = function(_, sql)
                    return stmtFor(sql)
                end,
                exec = function()
                    return 0
                end,
            },
        }, { __index = Database })

        assert.is_true(db:isBookTrackedByRegularShelf(77))
        assert.is_true(db:isBookTrackedOnlyByMagicShelf(77))
        local magic_only = db:getMagicOnlyShelfMappings()
        assert.are.equal(1, #magic_only)
        assert.are.equal(77, magic_only[1].book_id)
        assert.is_true(db:updateShelfMappingLocalPath(77, 5, "magic", "/magic/Title.epub"))
        assert.are.equal("/magic/Title.epub", updated_path)
    end)

    it("normalizes non-scalar shelf metadata before binding to sqlite", function()
        local bound_args = nil
        local bound_count = 0
        local fake_stmt = {
            bind = function(_, ...)
                bound_args = { ... }
                bound_count = select("#", ...)
                for i = 1, bound_count do
                    local value = bound_args[i]
                    local value_type = type(value)
                    assert.is_true(
                        value == nil or value_type == "string" or value_type == "number",
                        "unexpected sqlite bind type at arg " .. tostring(i) .. ": " .. value_type
                    )
                end
            end,
            step = function()
                return 101
            end,
            close = function() end,
        }

        local db = setmetatable({
            conn = {
                prepare = function()
                    return fake_stmt
                end,
            },
        }, { __index = Database })

        assert.is_true(db:upsertShelfSyncEntry({
            book_id = "77",
            shelf_id = "5",
            shelf_type = "magic",
            remote_filename = { name = "Magic.epub" },
            remote_title = "Magic Title",
            remote_author = { "Author A", "Author B" },
            remote_format = { mime = "application/epub+zip" },
            remote_file_size_kb = { size = 128 },
            remote_series_name = false,
            remote_series_number = { number = 2 },
            remote_language = "th",
            local_path = "/books/Magic.epub",
            downloaded_at = "1710000000",
            last_seen_in_shelf_at = true,
            downloaded_by_grimmlink = 1,
        }))

        assert.are.equal(16, bound_count)
        assert.are.equal("th", bound_args[16])
        assert.are.equal(77, bound_args[1])
        assert.are.equal(5, bound_args[2])
        assert.are.equal("magic", bound_args[3])
        assert.are.equal("string", type(bound_args[4]))
        assert.are.equal("string", type(bound_args[6]))
        assert.is_nil(bound_args[8])
        assert.are.equal("false", bound_args[9])
        assert.is_nil(bound_args[10])
        assert.are.equal(1710000000, bound_args[12])
        assert.are.equal(1, bound_args[13])
    end)
end)
