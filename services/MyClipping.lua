-- This file contains modified code from KOReader, which is licensed under AGPL-3.0.  
-- The original copyright notices and license terms apply.  

local BookList = require("ui/widget/booklist")
local DocumentRegistry = require("document/documentregistry")
local md5 = require("ffi/sha2").md5
local _ = require("gettext")
local T = require("ffi/util").template

local MyClipping = {}

function MyClipping:new(o)
    if o == nil then o = {} end
    setmetatable(o, self)
    self.__index = self
    return o
end

-- clippings: main table to store parsed highlights and notes entries
-- {
--      ["Title(Author Name)"] = {
--          {
--              {
--                  ["page"] = 123,
--                  ["time"] = 1398127554,
--                  ["text"] = "Games of all sorts were played in homes and fields."
--              },
--              {
--                  ["page"] = 156,
--                  ["time"] = 1398128287,
--                  ["text"] = "There Spenser settled down to gentleman farming.",
--                  ["note"] = "This is a sample note.",
--              },
--              ["title"] = "Chapter I"
--          },
--      }
-- }

-- Map UTF-8 multi-byte sequences for accented Latin characters to their ASCII base.
-- Lua's string.lower/upper are ASCII-only, so accented chars must be stripped manually
-- to allow title matching across sources with different diacritic conventions
-- (e.g. Kindle "Kariênina" vs filename "Karienina").
local accent_map = {
    -- 2-byte sequences (U+00C0–U+00FF range)
    ["\xc3\x80"] = "a", ["\xc3\x81"] = "a", ["\xc3\x82"] = "a", ["\xc3\x83"] = "a",
    ["\xc3\x84"] = "a", ["\xc3\x85"] = "a", ["\xc3\x86"] = "ae",
    ["\xc3\x87"] = "c",
    ["\xc3\x88"] = "e", ["\xc3\x89"] = "e", ["\xc3\x8a"] = "e", ["\xc3\x8b"] = "e",
    ["\xc3\x8c"] = "i", ["\xc3\x8d"] = "i", ["\xc3\x8e"] = "i", ["\xc3\x8f"] = "i",
    ["\xc3\x91"] = "n",
    ["\xc3\x92"] = "o", ["\xc3\x93"] = "o", ["\xc3\x94"] = "o", ["\xc3\x95"] = "o",
    ["\xc3\x96"] = "o",
    ["\xc3\x99"] = "u", ["\xc3\x9a"] = "u", ["\xc3\x9b"] = "u", ["\xc3\x9c"] = "u",
    ["\xc3\x9d"] = "y",
    ["\xc3\xa0"] = "a", ["\xc3\xa1"] = "a", ["\xc3\xa2"] = "a", ["\xc3\xa3"] = "a",
    ["\xc3\xa4"] = "a", ["\xc3\xa5"] = "a", ["\xc3\xa6"] = "ae",
    ["\xc3\xa7"] = "c",
    ["\xc3\xa8"] = "e", ["\xc3\xa9"] = "e", ["\xc3\xaa"] = "e", ["\xc3\xab"] = "e",
    ["\xc3\xac"] = "i", ["\xc3\xad"] = "i", ["\xc3\xae"] = "i", ["\xc3\xaf"] = "i",
    ["\xc3\xb1"] = "n",
    ["\xc3\xb2"] = "o", ["\xc3\xb3"] = "o", ["\xc3\xb4"] = "o", ["\xc3\xb5"] = "o",
    ["\xc3\xb6"] = "o",
    ["\xc3\xb9"] = "u", ["\xc3\xba"] = "u", ["\xc3\xbb"] = "u", ["\xc3\xbc"] = "u",
    ["\xc3\xbd"] = "y", ["\xc3\xbf"] = "y",
}

local function normalize_accents(s)
    for pattern, replacement in pairs(accent_map) do
        s = s:gsub(pattern, replacement)
    end
    return s
end

-- Normalize a title for matching: lowercase, strip accents, strip trailing (...) and " - ..."
local function bare(s)
    s = (s or ""):lower():match("^%s*(.-)%s*$")
    -- Strip diacritics so "Kariênina" == "Karienina", "Tolstói" == "tolstoi", etc.
    s = normalize_accents(s)
    s = s:gsub("%s*%b()%s*$", "")
    s = s:gsub("%s*%-%s*.+$", "")
    s = s:match("^%s*(.-)%s*$")
    s = s:gsub("[:%_]", " ")
    s = s:gsub("%s+", " "):match("^%s*(.-)%s*$")
    return s
end

-- Exposed for external callers that need to normalize a title the same way
function MyClipping:bareTitle(s)
    return bare(s)
end

function MyClipping:parseFile(file_path, book_filter)
    local file = io.open(file_path, "r")
    local clippings = {}
    if file then
        local content = file:read("*a")
        file:close()
        if not self:parseNewFormat(content, clippings, book_filter) then
            self:parseOldFormat(content, clippings, book_filter)
        end
        content = nil  -- allow GC of the large string
    end
    return clippings
end

function MyClipping:parseNewFormat(content, clippings, book_filter)
    -- New format uses CJK full-width spaces (　) for indentation.
    -- Bail out immediately for old-format files to avoid building a lines array.
    if not content:find("　") then
        return false
    end

    local found = false
    local current_book = nil
    local current_chapter = nil
    local skip_book = false

    local lines = {}
    for line in content:gmatch("[^\n]+") do
        lines[#lines + 1] = line
    end

    local i = 1
    while i <= #lines do
        local line = lines[i]

        -- Book title: no CJK full-width space indent
        if not line:match("^　") and line:match("^%s*(.-)%s*$") ~= "" then
            current_book = line:match("^%s*(.-)%s*$")
            skip_book = book_filter and book_filter ~= "" and bare(current_book) ~= book_filter
            if not skip_book and not clippings[current_book] then
                clippings[current_book] = {
                    title = current_book,
                    author = _("Unknown Author"),
                }
                -- don't set found=true here: old-format files also have un-indented titles
            end
        end

        -- Chapter: single 　 prefix
        if line:match("^　[^　]") then
            current_chapter = line:match("^　%s*(.-)%s*$")
        end

        -- Page/Date line: double 　 prefix with --
        if line:match("^　　%-%-") and current_book then
            local page, date_str = line:match("Page:%s*(%d+),%s*added%s+on%s+(.+)")
            if page and date_str then
                i = i + 1
                while i <= #lines and lines[i]:match("^%s*$") do
                    i = i + 1
                end
                local text = ""
                while i <= #lines and not lines[i]:match("^%-=%-") do
                    text = text .. lines[i] .. "\n"
                    i = i + 1
                end
                text = self:getText(text)
                if text ~= "" and not skip_book then
                    table.insert(clippings[current_book], { {
                        page = page,
                        sort = "highlight",
                        time = self:getTime(date_str),
                        text = text,
                        chapter = current_chapter,
                    } })
                    found = true  -- CJK format confirmed: a real entry was parsed
                end
            end
        end

        i = i + 1
    end

    return found
end

function MyClipping:parseOldFormat(content, clippings, book_filter)
    -- Original My Clippings format parsing
    -- My Clippings format:
    -- Title(Author Name)
    -- Your Highlight on Page 123 | Added on Monday, April 21, 2014 10:08:07 PM
    --
    -- This is a sample highlight.
    -- Multi-line text also supported
    -- ==========
    local index = 1
    local title, author, info, text, skip_book
    for line in (content .. "\n"):gmatch("([^\n]*)\n") do
        line = line:match("^%s*(.-)%s*$") or ""
        if index == 1 then
            title, author = self:parseTitleFromPath(line)
            -- Skip books that don't match the filter — never allocate their strings
            skip_book = book_filter and book_filter ~= "" and bare(title) ~= book_filter
            if not skip_book then
                clippings[title] = clippings[title] or {
                    title = title,
                    author = author,
                }
            end
        elseif not skip_book then
            if index == 2 then
                info = self:getInfo(line)
                -- index == 3 is a blank line, skipped
            elseif index >= 4 and line ~= "==========" then
                -- Accumulate all text lines until separator
                if text then
                    text = text .. "\n" .. self:getText(line)
                else
                    text = self:getText(line)
                end
            end
        end
        if line == "==========" then
            if index >= 5 and not skip_book and text then
                local clipping = {
                    page = info.page or info.location or _("N/A"),
                    sort = info.sort,
                    time = info.time,
                    text = text,
                }
                -- we cannot extract chapter info so just insert clipping
                -- to a place holder chapter
                table.insert(clippings[title], { clipping })
            end
            index = 0
            text = nil
        end
        index = index + 1
    end
    
    -- Handle the last clipping if it doesn't have a trailing separator
    if index >= 5 and not skip_book and title and info and text then
        local clipping = {
            page = info.page or info.location or _("N/A"),
            sort = info.sort,
            time = info.time,
            text = text,
        }
        table.insert(clippings[title], { clipping })
    end
end

local extensions = {
    [".pdf"] = true,
    [".djvu"] = true,
    [".epub"] = true,
    [".fb2"] = true,
    [".mobi"] = true,
    [".txt"] = true,
    [".html"] = true,
    [".doc"] = true,
}

local function isEmpty(s)
    return s == nil or s == ""
end

-- first attempt to parse from document metadata
-- remove file extensions added by former KOReader
-- extract author name in "Title(Author)" format
-- extract author name in "Title - Author" format
function MyClipping:parseTitleFromPath(line)
    line = line:match("^%s*(.-)%s*$") or ""
    if extensions[line:sub(-4):lower()] then
        line = line:sub(1, -5)
    elseif extensions[line:sub(-5):lower()] then
        line = line:sub(1, -6)
    end
    local dummy, title, author
    dummy, dummy, title, author = line:find("(.-)%s*%((.*)%)")
    if not author then
        dummy, dummy, title, author = line:find("(.-)%s*-%s*(.*)")
    end
    title = title or line:match("^%s*(.-)%s*$")
    return isEmpty(title) and _("Unknown Book") or title,
           isEmpty(author) and _("Unknown Author") or author
end

local keywords = {
    ["highlight"] = {
        "Highlight",
        "标注",
        -- Portuguese (Kindle Brasil)
        "destaque",
        "Destaque",
    },
    ["note"] = {
        "Note",
        "笔记",
        -- Portuguese
        "nota",
        "Nota",
        "anotação",
        "Anotação",
    },
    ["bookmark"] = {
        "Bookmark",
        "书签",
        -- Portuguese
        "marcador",
        "Marcador",
    },
}

local months = {
    ["Jan"] = 1,
    ["Feb"] = 2,
    ["Mar"] = 3,
    ["Apr"] = 4,
    ["May"] = 5,
    ["Jun"] = 6,
    ["Jul"] = 7,
    ["Aug"] = 8,
    ["Sep"] = 9,
    ["Oct"] = 10,
    ["Nov"] = 11,
    ["Dec"] = 12,
    -- Portuguese month names (Kindle Brasil)
    ["janeiro"]   = 1,
    ["fevereiro"] = 2,
    ["março"]     = 3,
    ["abril"]     = 4,
    ["maio"]      = 5,
    ["junho"]     = 6,
    ["julho"]     = 7,
    ["agosto"]    = 8,
    ["setembro"]  = 9,
    ["outubro"]   = 10,
    ["novembro"]  = 11,
    ["dezembro"]  = 12,
    -- German month names (Kindle Germany)
    ["Januar"] = 1,
    ["Februar"] = 2,
    ["März"] = 3,
    ["April"] = 4,
    ["Mai"] = 5,
    ["Juni"] = 6,
    ["Juli"] = 7,
    ["August"] = 8,
    ["September"] = 9,
    ["Oktober"] = 10,
    ["November"] = 11,
    ["Dezember"] = 12,
}

local pms = {
    ["PM"] = 12,
    ["下午"] = 12,
}

function MyClipping:getTime(line)
    if not line then return end
    local _, _, year, month, day = line:find("(%d+)年(%d+)月(%d+)日")
    if not year or not month or not day then
        _, _, year, month, day = line:find("(%d%d%d%d)-(%d%d)-(%d%d)")
    end
    if not year or not month or not day then
        local german_day, german_month, german_year = line:match("(%d+)%.%s+([^%s]+)%s+(%d%d%d%d)")

        if german_month and months[german_month] then
            day = german_day
            month = months[german_month]
            year = german_year
        end
    end
    if not year or not month or not day then
        for k, v in pairs(months) do
            if line:find(k) then
                month = v
                _, _, day = line:find(" (%d?%d)[, ]")
                _, _, year = line:find(" (%d%d%d%d)")
                break
            end
        end
    end

    local _, _, hour, minute, second = line:find("(%d+):(%d+):(%d+)")
    if year and month and day and hour and minute and second then
        for k, v in pairs(pms) do
            if line:find(k) then
                hour = hour + v
                break
            end
        end
        local time = os.time({
            year = year, month = month, day = day,
            hour = hour, min = minute, sec = second,
        })

        return time
    end
end

function MyClipping:getInfo(line)
    local info = {}
    line = line or ""
    if line:find("Ihre Markierung", 1, true)
        or line:find("Deine Markierung", 1, true) then
        info.sort = "highlight"
        info.page = line:match("auf Seite%s+(%d+)")
        info.location = line:match("bei Position%s+(%d+%-?%d*)")
        info.time = self:getTime(line)
        return info
    end
    local _, _, part1, part2 = line:find("(.+)%s*|%s*(.+)")

    -- find entry type and location
    for sort, words in pairs(keywords) do
        for _, word in ipairs(words) do
            if part1 and part1:lower():find(word:lower()) then
                info.sort = sort
                info.location = part1:match("(%d+-?%d+)")
                break
            end
        end
    end

    -- find entry created time
    info.time = self:getTime(part2 or "")

    return info
end

function MyClipping:getText(line)
    line = line or ""
    -- Replace non-breaking space (U+00A0) which Lua's %s won't strip
    line = line:gsub("\xc2\xa0", " ")
    return line:match("^%s*(.-)%s*$") or ""
end

-- get PNG string and md5 hash
function MyClipping:getImage(image)
    --DEBUG("image", image)
    local doc = DocumentRegistry:openDocument(image.file)
    if doc then
        local png = doc:clipPagePNGString(image.pos0, image.pos1,
                image.pboxes, image.drawer)
        --doc:clipPagePNGFile(image.pos0, image.pos1,
                --image.pboxes, image.drawer, "/tmp/"..md5(png)..".png")
        doc:close()
        if png then return { png = png, hash = md5(png) } end
    end
end

function MyClipping:parseAnnotations(annotations, book)
    local settings = G_reader_settings:readSetting("exporter")
    for _, item in ipairs(annotations) do
        if item.drawer and not (settings.highlight_styles and settings.highlight_styles[item.drawer] == false) then
            local clipping = {
                sort    = "highlight",
                page    = item.pageref or item.pageno,
                time    = self:getTime(item.datetime),
                text    = self:getText(item.text),
                note    = item.note and self:getText(item.note),
                chapter = item.chapter,
                drawer  = item.drawer,
                color   = item.color,
                pn_xp   = item.page,
            }
            table.insert(book, { clipping })
        end
    end
end

function MyClipping:parseHighlight(highlights, bookmarks, book)
    --DEBUG("book", book.file)

    -- create a translated pattern that matches bookmark auto-text
    -- see ReaderBookmark:getBookmarkAutoText and ReaderBookmark:getBookmarkPageString
    --- @todo Remove this once we get rid of auto-text or improve the data model.
    local pattern = "^" .. T(_("Page %1 %2 @ %3"),
                               "%[?%d*%]?%d+",
                               "(.*)",
                               "%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d") .. "$"

    local orphan_highlights = {}
    local settings = G_reader_settings:readSetting("exporter")
    for page, items in pairs(highlights) do
        for _, item in ipairs(items) do
            if not (settings.highlight_styles and settings.highlight_styles[item.drawer] == false) then
                local clipping = {
                    sort    = "highlight",
                    page    = page,
                    time    = self:getTime(item.datetime or ""),
                    text    = self:getText(item.text),
                    chapter = item.chapter,
                    drawer  = item.drawer,
                    pn_xp   = item.page,
                }
                local bookmark_found = false
                for _, bookmark in pairs(bookmarks) do
                    if bookmark.datetime == item.datetime then
                        if bookmark.text then
                            local bookmark_quote = bookmark.text:match(pattern)
                            if bookmark_quote ~= clipping.text and bookmark.text ~= clipping.text then
                                -- use modified quoted text or entire bookmark text if it's not a match
                                clipping.note = bookmark_quote or bookmark.text
                            end
                        end
                        bookmark_found = true
                        break
                    end
                end
                if not bookmark_found then
                    table.insert(orphan_highlights, { clipping })
                end
                if item.text == "" and item.pos0 and item.pos1 and
                        item.pos0.x and item.pos0.y and
                        item.pos1.x and item.pos1.y then
                    -- highlights in reflowing mode don't have page in pos
                    if item.pos0.page == nil then item.pos0.page = page end
                    if item.pos1.page == nil then item.pos1.page = page end
                    local image = {}
                    image.file = book.file
                    image.pos0, image.pos1 = item.pos0, item.pos1
                    image.pboxes = item.pboxes
                    image.drawer = item.drawer
                    clipping.image = self:getImage(image)
                end
                --- @todo Store chapter info when exporting highlights.
                if (bookmark_found and clipping.text and clipping.text ~= "") or clipping.image then
                    table.insert(book, { clipping })
                end
            end
        end
    end
    -- A table to map bookmarks timestamp to index in the bookmarks table
    -- to facilitate sorting clippings by their position in the book
    -- since highlights are not sorted by position while bookmarks are.
    local bookmark_indexes = {}
    for i, bookmark in ipairs(bookmarks) do
        bookmark_indexes[self:getTime(bookmark.datetime)] = i
    end
    -- Sort clippings by their position in the book.
    table.sort(book, function(v1, v2) return bookmark_indexes[v1[1].time] > bookmark_indexes[v2[1].time] end)
     -- Place orphans at the end
    for _, v in ipairs(orphan_highlights) do
        table.insert(book, v)
    end
end

function MyClipping:getTitleAuthor(filepath, props)
    local _, _, doc_name = filepath:find(".*/(.*)")
    local parsed_title, parsed_author = self:parseTitleFromPath(doc_name)
    return isEmpty(props.title) and parsed_title or props.title,
           isEmpty(props.authors) and parsed_author or props.authors
end

function MyClipping:getClippingsFromBook(clippings, doc_path)
    local doc_settings = BookList.getDocSettings(doc_path)
    local highlights, bookmarks
    local annotations = doc_settings:readSetting("annotations")
    if annotations == nil then
        highlights = doc_settings:readSetting("highlight")
        if highlights == nil then return end
        bookmarks = doc_settings:readSetting("bookmarks")
    end
    local props = doc_settings:readSetting("doc_props")
    props = self.ui.bookinfo.extendProps(props, doc_path)
    local title, author = self:getTitleAuthor(doc_path, props)
    clippings[title] = {
        file = doc_path,
        title = title,
        author = author,
        number_of_pages = doc_settings:readSetting("doc_pages"),
    }
    if annotations then
        self:parseAnnotations(annotations, clippings[title])
    else
        self:parseHighlight(highlights, bookmarks, clippings[title])
    end
end

function MyClipping:parseHistory()
    local clippings = {}
    for _, item in ipairs(require("readhistory").hist) do
        if not item.dim and BookList.hasBookBeenOpened(item.file) then
            self:getClippingsFromBook(clippings, item.file)
        end
    end
    return clippings
end

function MyClipping:parseFiles(files)
    local clippings = {}
    for file in pairs(files) do
        if BookList.hasBookBeenOpened(file) then
            self:getClippingsFromBook(clippings, file)
        end
    end
    return clippings
end

function MyClipping:parseCurrentDoc()
    local clippings = {}
    local title, author = self:getTitleAuthor(self.ui.document.file, self.ui.doc_props)
    clippings[title] = {
        file = self.ui.document.file,
        title = title,
        author = author,
        number_of_pages = self.ui.view.footer.pages,
    }
    self:parseAnnotations(self.ui.annotation.annotations, clippings[title])
    return clippings
end

function MyClipping:serializeClippings(clippings)
    if type(clippings) ~= "table" then return end
    local exportables = {}
    for _title, booknotes in pairs(clippings) do
        table.insert(exportables, booknotes)
    end
    if #exportables == 0 then
        UIManager:show(InfoMessage:new{ text = _("No highlights to export") })
        return
    end
    local timestamp = os.time()
    for i, clipping in ipairs(exportables) do
        logger.dbg("Clipping " .. i .. ": " .. tostring(clipping))
    end

    return RapidJSON.encode(exportables, { indent = true })
end

return MyClipping
