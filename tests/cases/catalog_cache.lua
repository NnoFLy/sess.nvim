fixture.setup()

local api = require("sess.api")
local storage = require("sess.storage")

local ok, err, item = api.session.create(fixture.directory("project"), { name = "project" })
assert(ok, err)
local catalog_path = fixture.root .. "/store/catalog.json"
assert(vim.fn.filereadable(catalog_path) == 1)

-- Normal catalog reads do not fall back to one metadata file per session.
local read_metadata = storage.read_metadata
storage.read_metadata = function()
    error("metadata fallback should not be used")
end
local listed_ok, listed_err, listed = api.session.list()
storage.read_metadata = read_metadata
assert(listed_ok, listed_err)
fixture.equal(item.id, listed[1].id)

local updated = vim.deepcopy(item.metadata)
updated.name = "updated"
assert(storage.write_metadata(item.id, updated))
local refreshed_ok, refreshed_err, refreshed = api.session.get(item.id)
assert(refreshed_ok, refreshed_err)
fixture.equal("updated", refreshed.metadata.name)

local marks = assert(storage.read_marks())
marks.a = item.id
assert(storage.write_marks(marks))
local cached = assert(storage.read_marks())
local fs_read = vim.uv.fs_read
vim.uv.fs_read = function()
    error("mark cache should avoid rereading the registry")
end
local cached_again, cached_err = storage.read_marks()
vim.uv.fs_read = fs_read
assert(cached_again, cached_err)
fixture.equal(cached, cached_again)

-- Exact ID lookups must not rescan the whole catalog.
local list_metadata = storage.list_metadata
storage.list_metadata = function()
    error("exact ID lookup should not list the catalog")
end
local direct_ok, direct_err, direct_item = api.session.get(item.id)
storage.list_metadata = list_metadata
assert(direct_ok, direct_err)
fixture.equal(item.id, direct_item.id)

-- Resolve all marks against one catalog snapshot instead of one scan per mark.
local list_calls = 0
storage.list_metadata = function(...)
    list_calls = list_calls + 1
    return list_metadata(...)
end
local marks_ok, marks_err = api.session.list_marks()
storage.list_metadata = list_metadata
assert(marks_ok, marks_err)
fixture.equal(1, list_calls)

-- External writers must invalidate cached presence, contents, and errors.
local mark_path = fixture.root .. "/store/marks.json"
assert(vim.uv.fs_unlink(mark_path))
fixture.equal({}, assert(storage.read_marks()))
local function external_marks(value)
    vim.fn.writefile({ vim.json.encode({ version = 1, marks = value }) }, mark_path)
end
external_marks({ b = item.id })
fixture.equal({ b = item.id }, assert(storage.read_marks()))
external_marks({ c = item.id })
fixture.equal({ c = item.id }, assert(storage.read_marks()))
vim.fn.writefile({ "not JSON" }, mark_path)
local invalid_marks, invalid_err = storage.read_marks()
assert(not invalid_marks and invalid_err:match("invalid JSON"), tostring(invalid_err))
external_marks({ a = item.id })
fixture.equal({ a = item.id }, assert(storage.read_marks()))

-- Replacement can commit before descriptor cleanup reports failure.
local rename, close = vim.uv.fs_rename, vim.uv.fs_close
local committed_parent
vim.uv.fs_rename = function(source, destination)
    local renamed, rename_err = rename(source, destination)
    if renamed and destination:match("/marks%.json$") then
        committed_parent = tonumber(destination:match("/fd/(%d+)/marks%.json$"))
    end
    return renamed, rename_err
end
vim.uv.fs_close = function(fd)
    if fd == committed_parent then
        return nil, "injected post-rename close failure"
    end
    return close(fd)
end
local written, write_err = storage.write_marks({ d = item.id })
vim.uv.fs_rename, vim.uv.fs_close = rename, close
if committed_parent then
    assert(not written and write_err:match("post%-rename close failure"), tostring(write_err))
else
    assert(written, write_err)
end
fixture.equal({ d = item.id }, assert(storage.read_marks()))

-- Invalid IDs and corrupt records retain diagnostics without rebuilding on
-- every picker invocation. Only a changed record should force another read.
vim.fn.mkdir(fixture.root .. "/store/sessions/bad!", "p")
assert(storage.create("corrupt"))
vim.fn.writefile({ "broken" }, fixture.root .. "/store/sessions/corrupt/metadata.json")
local first_list_ok, first_list_err, _, first_diagnostics = api.session.list()
assert(first_list_ok, first_list_err)
fixture.equal(2, #first_diagnostics)
vim.uv.fs_read = function()
    error("unchanged damaged store should not rebuild the catalog")
end
local second_list_ok, second_list_err, _, second_diagnostics = api.session.list()
vim.uv.fs_read = fs_read
assert(second_list_ok, second_list_err)
fixture.equal(first_diagnostics, second_diagnostics)
assert(storage.delete("corrupt", true))
assert(vim.fn.delete(fixture.root .. "/store/sessions/bad!", "d") == 0)
assert(api.session.list())

local metadata_path = fixture.root .. "/store/sessions/" .. item.id .. "/metadata.json"
local function external_metadata(path, name)
    local metadata = vim.deepcopy(updated)
    metadata.name = name
    assert(vim.fn.writefile({ vim.json.encode(metadata) }, path) == 0)
end

-- Cold loads, warm hits, and rebuilds all use one directory scan per read.
local function catalog_read(expect_no_reads)
    local list, lstat = storage.list, vim.uv.fs_lstat
    local scans, stamps, reads = 0, 0, 0
    storage.list = function(...)
        scans = scans + 1
        return list(...)
    end
    vim.uv.fs_lstat = function(path, ...)
        if path == metadata_path then
            stamps = stamps + 1
        end
        return lstat(path, ...)
    end
    local read = vim.uv.fs_read
    vim.uv.fs_read = function(...)
        reads = reads + 1
        return read(...)
    end
    local records, list_err, diagnostics = storage.list_metadata()
    storage.list, vim.uv.fs_lstat, vim.uv.fs_read = list, lstat, read
    assert(not list_err, list_err)
    fixture.equal(1, scans)
    if expect_no_reads then
        fixture.equal(1, stamps)
        fixture.equal(0, reads)
    else
        -- One validation; the pathname fallback may also inspect before open.
        assert(stamps <= 2, "metadata was repeatedly validated")
    end
    return records, diagnostics
end

assert(storage.init(fixture.root .. "/store"))
fixture.equal("updated", catalog_read()[item.id].name)
local caller_records = catalog_read(true)
fixture.equal("updated", caller_records[item.id].name)
caller_records[item.id].name = "caller-only change"
fixture.equal("updated", catalog_read(true)[item.id].name)

local external_dir = fixture.root .. "/store/sessions/external"
assert(vim.fn.mkdir(external_dir, "p") == 1)
external_metadata(external_dir .. "/metadata.json", "external addition")
fixture.equal("external addition", catalog_read().external.name)
external_metadata(metadata_path, "external edit")
fixture.equal("external edit", catalog_read()[item.id].name)
assert(vim.fn.delete(external_dir, "rf") == 0)
fixture.equal(nil, catalog_read().external)

-- An unchanged missing metadata file is reported without rereading the store.
assert(vim.uv.fs_unlink(metadata_path))
local missing_records, missing_diagnostics = catalog_read()
fixture.equal(nil, missing_records[item.id])
fixture.equal(1, #missing_diagnostics)
local _, still_missing_diagnostics = catalog_read(true)
fixture.equal(missing_diagnostics, still_missing_diagnostics)

-- A partial write is reported and left untouched; completing it makes it visible.
assert(vim.fn.writefile({ '{"version":' }, metadata_path) == 0)
local partial_records, partial_diagnostics = catalog_read()
fixture.equal(nil, partial_records[item.id])
assert(table.concat(partial_diagnostics, "; "):match("invalid JSON"))
fixture.equal({ '{"version":' }, vim.fn.readfile(metadata_path))
local _, repeated_diagnostics = catalog_read(true)
fixture.equal(partial_diagnostics, repeated_diagnostics)
external_metadata(metadata_path, "completed write")
fixture.equal("completed write", catalog_read()[item.id].name)

-- A transient read failure must not cache a skip for unchanged valid bytes.
external_metadata(metadata_path, "read retry")
local retry_stat = assert(vim.uv.fs_lstat(metadata_path))
vim.uv.fs_read = function(fd, ...)
    local stat = assert(vim.uv.fs_fstat(fd))
    if stat.dev == retry_stat.dev and stat.ino == retry_stat.ino then
        return nil, "injected metadata read failure"
    end
    return fs_read(fd, ...)
end
local failed_records, read_diagnostics = catalog_read()
vim.uv.fs_read = fs_read
fixture.equal(nil, failed_records[item.id])
assert(table.concat(read_diagnostics, "; "):match("injected metadata read failure"))
local retried_records, retried_diagnostics = catalog_read()
fixture.equal("read retry", retried_records[item.id].name)
fixture.equal({}, retried_diagnostics)

-- Replace the pathname after the metadata descriptor has supplied its bytes.
-- The old bytes cannot be cached with the replacement's stamp.
external_metadata(metadata_path, "opened generation")
local opened_stat = assert(vim.uv.fs_lstat(metadata_path))
local next_path = metadata_path .. ".next"
external_metadata(next_path, "replacement generation")
local replaced = false
vim.uv.fs_close = function(fd)
    local stat = vim.uv.fs_fstat(fd)
    local closed, close_err = close(fd)
    if
        closed
        and not replaced
        and stat
        and stat.dev == opened_stat.dev
        and stat.ino == opened_stat.ino
    then
        assert(rename(next_path, metadata_path))
        replaced = true
    end
    return closed, close_err
end
local opened_records = catalog_read()
vim.uv.fs_close = close
assert(replaced)
fixture.equal("opened generation", opened_records[item.id].name)
fixture.equal("replacement generation", catalog_read()[item.id].name)

-- A competing writer can also replace a successful local metadata write before
-- catalog maintenance starts. The catalog must index the on-disk bytes.
external_metadata(next_path, "competing writer")
vim.uv.fs_rename = function(source, destination)
    local renamed, rename_err = rename(source, destination)
    if renamed and destination:match("/metadata%.json$") then
        assert(rename(next_path, metadata_path))
    end
    return renamed, rename_err
end
local write_ok, metadata_write_err = storage.write_metadata(item.id, updated)
vim.uv.fs_rename = rename
assert(write_ok, metadata_write_err)
fixture.equal("competing writer", catalog_read(true)[item.id].name)

-- One failed index publication must be reported, not retried within the
-- metadata write or retained as a diagnostic after a successful read.
local publications = 0
vim.uv.fs_rename = function(source, destination)
    if destination:match("/catalog%.json$") then
        publications = publications + 1
        if publications == 1 then
            return nil, "injected catalog publication failure"
        end
    end
    return rename(source, destination)
end
local indexed, index_err, committed = storage.write_metadata(item.id, updated)
vim.uv.fs_rename = rename
assert(not indexed and committed and index_err:match("injected catalog publication failure"))
fixture.equal(1, publications)
fixture.equal(updated, assert(storage.read_metadata(item.id)))

-- Failed publication during a list still returns usable rows. A subsequent
-- list must retry rather than returning that transient diagnostic from cache.
vim.uv.fs_rename = function(source, destination)
    if destination:match("/catalog%.json$") then
        return nil, "injected catalog publication failure"
    end
    return rename(source, destination)
end
local unindexed, unindexed_diagnostics = catalog_read()
vim.uv.fs_rename = rename
fixture.equal(updated, unindexed[item.id])
assert(table.concat(unindexed_diagnostics, "; "):match("injected catalog publication failure"))
local reindexed, reindexed_diagnostics = catalog_read()
fixture.equal(updated, reindexed[item.id])
fixture.equal({}, reindexed_diagnostics)

-- A same-length atomic replacement with preserved mtime is still a change.
local previous_stat = assert(vim.uv.fs_lstat(metadata_path))
local replacement = metadata_path .. ".replacement"
local file = assert(io.open(replacement, "wb"))
assert(file:write(string.rep("x", previous_stat.size)))
assert(file:close())
assert(
    vim.uv.fs_utime(
        replacement,
        previous_stat.atime.sec + previous_stat.atime.nsec / 1e9,
        previous_stat.mtime.sec + previous_stat.mtime.nsec / 1e9
    )
)
assert(vim.uv.fs_rename(replacement, metadata_path))
local changed_ok, changed_err, changed_sessions, changed_diagnostics = api.session.list()
assert(changed_ok, changed_err)
fixture.equal({}, changed_sessions)
assert(table.concat(changed_diagnostics, "; "):match("invalid JSON"))

-- A catalog readback failure after metadata publication must not delete it.
local published
vim.uv.fs_rename = function(source, destination)
    local renamed, rename_err = rename(source, destination)
    if renamed and destination:match("/metadata%.json$") then
        published = assert(vim.uv.fs_lstat(destination))
    end
    return renamed, rename_err
end
vim.uv.fs_read = function(fd, ...)
    local stat = assert(vim.uv.fs_fstat(fd))
    if published and stat.dev == published.dev and stat.ino == published.ino then
        return nil, "injected catalog readback failure"
    end
    return fs_read(fd, ...)
end
local created, create_err = storage.create_with_metadata("index_failure", updated)
vim.uv.fs_rename, vim.uv.fs_read = rename, fs_read
assert(published)
assert(not created and create_err:match("injected catalog readback failure"), tostring(create_err))
fixture.equal(updated, assert(storage.read_metadata("index_failure")))
