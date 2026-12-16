describe("SimpleUI Shelf Sync icon", function()
    local fs = require("lfs")
    local install = require("grimmlink_lifecycle_controller").installShelfIcon
    local root, folder, icon, storage

    before_each(function()
        root = os.tmpname()
        os.remove(root)
        assert(fs.mkdir(root))
        folder = root .. "/simpleui/sui_icons"
        icon = folder .. "/GrimmLink_Shelf_Sync.svg"
        storage = {getSettingsDir=function() return root end}
    end)

    after_each(function()
        os.remove(icon)
        fs.rmdir(folder)
        fs.rmdir(root .. "/simpleui")
        fs.rmdir(root)
    end)

    it("leaves installations without SimpleUI alone", function()
        install(root, storage, fs)
        assert.is_nil(fs.attributes(root .. "/simpleui"))
    end)

    it("installs the bundled SVG and respects user replacements", function()
        assert(fs.mkdir(root .. "/simpleui"))
        install(".", storage, fs)
        local input = assert(io.open(icon, "rb"))
        assert.matches("<svg", input:read("*a"))
        input:close()
        local replacement = assert(io.open(icon, "wb"))
        replacement:write("custom")
        replacement:close()
        install(".", storage, fs)
        assert.are.equal(6, fs.attributes(icon, "size"))
        assert.is_nil(fs.attributes(icon .. ".tmp"))
    end)
end)
