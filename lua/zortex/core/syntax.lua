-- core/syntax.lua - The Zortex grammar: one parser for lines and inline spans
--
-- Every module that needs to know what a line *is* asks this module: the
-- document tree, highlighting, folding, tasks, the calendar, OKR, link
-- extraction and completion. It is plain Lua (no vim.* APIs) and returns
-- plain tables, so the same parser can run outside Neovim and its output can
-- be serialized as-is (see zortex.query and tests/fixtures/ast).
--
--   local syntax = require("zortex.core.syntax")
--   local ast = syntax.parse(lines, { inline = true })
--   ast.header                 { names, tags, tag_lines, name_lnum, last_lnum }
--   ast.lines[lnum]            line descriptor (below)
--   ast.sections               structural lines in order { lnum, type, level, text, names? }
--   ast.blocks                 multi-line blocks { kind = "code"|"math"|"table", start, finish, lang? }
--   ast.breaks                 rule lines ("---") in order: each ends the bold headings and labels
--                              open above it, back to the heading (core/section)
--
-- Line descriptor:
--   kind         blank | article | tag | heading | bold_heading | label | item
--                | text | fence | code | math_fence | math | table | quote
--                | footnote
--   indent       leading whitespace width (bytes)
--   section      true for structural lines (article in the header, heading,
--                bold_heading, label); level = structural level
--                (constants.SECTION_HIERARCHY), text = display text with
--                attributes stripped
--   heading      number of "#" (headings)
--   item         list-item details:
--                  marker        "-", "1.", "A.", or "14:00"
--                  marker_type   "bullet" | "ordered" | "time"
--                  marker_col    0-based column of the marker
--                  time          { from = "14:00", to = "16:00"? } (time items)
--                  key, key_col  "KR1" in "- KR1: [ ] text", "Label" in "- Label:: text"
--                  label         true when the key reads as a label: "Key::",
--                                or "Key:" passing the label rule (M.soft_label)
--                  mark, mark_col checkbox character and column ("[x]" -> "x")
--   key, key_col, key_len  text lines starting with a label: "Label:: text",
--                or "Label: text" / "Label:" passing the label rule
--   content_col  0-based column where inline content starts
--   content_end  0-based exclusive end of inline content (bold headings and
--                labels: their colons)
--   lang         code fences
--   inline       inline spans (when parsed with { inline = true })
--
-- Inline span (all columns 0-based, end exclusive):
--   { type, s, e, ... }
--   link         definition                      [Projects/#1 Programming]
--                text, def_s (display text)      [the zortex plugin](P/#1.4)
--   live_link    definition                      ![Article]
--                text?, def_s                    ![alt text](./pic.png)
--   tag_search   content                         @[cars parts]
--                embed (true: shown in place)    !@[cars parts]
--   markdown     text, url                       [text](https://...)
--   footnote_ref id                              [^1]
--   url          url                             https://...
--   filepath     path                            ./image.png, ~/notes
--   attribute    key, value?                     @size(lg), @p1, @rust
--   code         inner_s, inner_e                `code`
--   math         inner_s, inner_e, display       $x^2$, $$x$$
--   bold/italic  inner_s, inner_e, children      **text**, *text*
--   time         value                           14:00
local M = {}

local constants = require("zortex.constants")

M.VERSION = 1

local HIERARCHY = constants.SECTION_HIERARCHY
local T = constants.SECTION_TYPE

local TAG_LINE = "^@%w+" -- "@P", "@Archive" (header tags)

-- =============================================================================
-- Small helpers
-- =============================================================================

-- A footnote's id, "[^1]", "[^note-2]", "[^Smith, 2020]": anything but
-- brackets, not starting with a space
local FOOTNOTE_ID = "[^%]%[%s][^%]%[]*"

local function trim(s)
	return (s:match("^%s*(.-)%s*$")) or ""
end
M.trim = trim

--- Case-insensitive membership test (header names and tags).
function M.list_has(list, value)
	if not list or not value then
		return false
	end
	value = value:lower()
	for _, v in ipairs(list) do
		if v:lower() == value then
			return true
		end
	end
	return false
end

--- Strip inline attributes (`@key(value)` and bare `@word`) from text:
--- "1.4 - zortex @p1 @size(lg)" -> "1.4 - zortex". Only tokens that start a
--- word are removed, so "me@example.com" is left alone.
function M.strip_attributes(text)
	if not text then
		return ""
	end
	local s = " " .. text
	s = s:gsub("%s@[%w_]+%b()", "")
	s = s:gsub("%s@[%w_%-]+", "")
	return trim((s:gsub("%s+", " ")))
end

-- =============================================================================
-- Header
-- =============================================================================

--- The header block at the top of a note: article names (`@@Name`) and tags
--- (`@Tag`, `@key(value)`). Blank lines are skipped; the header ends at the
--- first other line.
---@return { names: string[], tags: string[], tag_lines: string[], name_lnum: integer?, last_lnum: integer }
function M.parse_header(lines, max_lines)
	local header = { names = {}, tags = {}, tag_lines = {}, name_lnum = nil, last_lnum = 0 }
	if not lines then
		return header
	end
	for lnum = 1, math.min(#lines, max_lines or 50) do
		local line = lines[lnum]
		local name = line:match("^@@(.+)")
		if name then
			header.names[#header.names + 1] = trim(name)
			header.name_lnum = header.name_lnum or lnum
			header.last_lnum = lnum
		elseif line:match(TAG_LINE) then
			header.tags[#header.tags + 1] = trim(line:sub(2))
			header.tag_lines[#header.tag_lines + 1] = line
			header.last_lnum = lnum
		elseif line:match("%S") then
			break
		end
	end
	return header
end

-- =============================================================================
-- List items
-- =============================================================================

-- The label rule for "Key:" (one colon): Config.syntax.label_max_words
-- (0: off) and label_pattern (a Lua pattern; nil: off), core/syntax_config.
-- "Key::" is always a label.
M.MAX_LABEL_WORDS = 3
M.LABEL_PATTERN = nil

local function word_count(s)
	local n = 0
	for _ in s:gmatch("%S+") do
		n = n + 1
	end
	return n
end

--- Does "key:" (one colon) read as a label? `key` is the text before the
--- colon: it passes when, attributes stripped, it has at most
--- M.MAX_LABEL_WORDS words or matches M.LABEL_PATTERN.
function M.soft_label(key)
	local text = M.strip_attributes(key or "")
	if text == "" then
		return false
	end
	if M.LABEL_PATTERN then
		local ok, found = pcall(string.find, text, M.LABEL_PATTERN)
		if ok and found then
			return true
		end
	end
	return M.MAX_LABEL_WORDS > 0 and word_count(text) <= M.MAX_LABEL_WORDS
end

--- Set the label rule (Config.syntax): label_max_words, label_pattern.
--- Returns false and the error for a pattern Lua can't read (it is then off).
function M.configure(opts)
	opts = opts or {}
	M.MAX_LABEL_WORDS = math.max(0, math.floor(tonumber(opts.label_max_words) or 3))
	local pattern = opts.label_pattern
	M.LABEL_PATTERN = nil
	if type(pattern) == "string" and pattern ~= "" then
		local ok, err = pcall(string.find, "", pattern)
		if not ok then
			return false, err
		end
		M.LABEL_PATTERN = pattern
	end
	return true
end

-- "Key:: rest" or "Key: rest" at the start of `text`, or a key ending it
-- ("Key::", "Key:") -> key, length incl. the colons and spaces after,
-- colons (1 or 2). Text must follow after a space, so
-- "14:00", "https://…" and "a::b" have no key. "Key::" keys are any text
-- without a colon; "Key:" keys start with a word character, have no
-- sentence (". ") and don't end in "*" ("**Bold**: text" is bold text).
local function match_key(text)
	local key, sep = text:match("^([^%s:][^:]-)(::%s*)")
	local colons = 2
	if not key then
		key, sep = text:match("^(%w[^:]-)(:%s*)")
		colons = 1
		if not key or key:find("%.%s") or key:find("%*$") or #key > 60 then
			return nil
		end
	end
	if key:find("%s$") or M.strip_attributes(key) == "" then
		return nil
	end
	local after = text:sub(#key + #sep + 1)
	if after ~= "" and not sep:find("%s") then
		return nil
	end
	return key, #key + #sep, colons
end

-- Checkbox "[x] text" at the start of `text` -> mark, consumed length.
-- A checkbox needs text after it ("- [ ]" alone is not a task yet).
local function match_checkbox(text)
	local mark, sep = text:match("^%[(.)%](%s+)%S")
	if mark then
		return mark, 3 + #sep
	end
	return nil
end

--- List-item details for a line, or nil. See the module header.
function M.item(line)
	local indent = line:match("^%s*")
	local pos = #indent + 1 -- 1-based start of the marker
	local rest = line:sub(pos)
	local item

	local sp = rest:match("^%-(%s+)")
	if sp then
		item = { marker = "-", marker_type = "bullet", consumed = 1 + #sp }
	elseif rest:match("^%-%[") or rest == "-" then
		item = { marker = "-", marker_type = "bullet", consumed = 1 }
	else
		local from, to, sp2 = rest:match("^(%d%d?:%d%d)%s*%-%s*(%d%d?:%d%d)(%s+)")
		if from then
			local consumed = #rest:match("^%d%d?:%d%d%s*%-%s*%d%d?:%d%d") + #sp2
			item = {
				marker = rest:sub(1, consumed - #sp2),
				marker_type = "time",
				time = { from = from, to = to },
				consumed = consumed,
			}
		else
			local at, sp3 = rest:match("^(%d%d?:%d%d)(%s+)")
			if at then
				item = { marker = at, marker_type = "time", time = { at = at }, consumed = #at + #sp3 }
			else
				local num, sp4 = rest:match("^(%d+%.)(%s+)")
				if not num then
					num, sp4 = rest:match("^(%a%.)(%s+)")
				end
				if num then
					item = { marker = num, marker_type = "ordered", consumed = #num + #sp4 }
				end
			end
		end
	end
	if not item then
		return nil
	end

	item.marker_col = pos - 1
	local col = pos - 1 + item.consumed -- 0-based column after the marker
	item.consumed = nil

	if item.marker_type == "bullet" then
		local text = line:sub(col + 1)
		local mark, n = match_checkbox(text)
		if mark then
			item.mark, item.mark_col = mark, col
			col = col + n
		else
			local key, kn, colons = match_key(text)
			if key then
				item.key, item.key_col = key, col
				item.label = (colons == 2 or M.soft_label(key)) or nil
				local after = col + kn
				local mark2, n2 = match_checkbox(line:sub(after + 1))
				if mark2 then
					item.mark, item.mark_col = mark2, after
					col = after + n2
				end
			end
		end
	elseif item.marker_type == "time" then
		-- a timed task: "16:00 [ ] Task", "16:00 - 17:00 [ ] Task"
		local mark, n = match_checkbox(line:sub(col + 1))
		if mark then
			item.mark, item.mark_col = mark, col
			col = col + n
		end
	end
	item.content_col = col
	return item
end

-- =============================================================================
-- Single lines
-- =============================================================================

-- A whole line "Text::" or "Text:::" (spaces may follow): its indent, text
-- and number of colons. The text ends in neither a space nor a colon, so
-- "Text::::" and "Text ::" are nothing.
local function colon_run(line)
	local indent, text, colons = line:match("^(%s*)(.-[^%s:])(:+)%s*$")
	if text and (#colons == 2 or #colons == 3) and M.strip_attributes(text) ~= "" then
		return #indent, text, #colons
	end
end

local function count(s, ch)
	local n = 0
	for _ in s:gmatch(ch) do
		n = n + 1
	end
	return n
end

local function section_level(stype, heading, indent)
	return HIERARCHY.get_priority(stype, heading, indent)
end

-- Display text of a section line (attributes stripped): the heading after
-- its "#"s, a label or bold heading without its colons
local function section_text(line, kind)
	if kind == T.HEADING then
		return M.strip_attributes(line:match("^#+%s+(.+)") or line:gsub("^#+%s*", ""))
	elseif kind == T.BOLD_HEADING or kind == T.LABEL then
		local text = line:match("^%s*(.-[^%s:]):+%s*$")
		return M.strip_attributes(text or trim(line))
	end
	return trim(line)
end
M.section_text = section_text

--- Classify one line on its own (no header or code-block context).
--- Lines inside the header or a fenced block are classified by M.parse.
function M.classify(line)
	local indent = #line:match("^%s*")
	if not line:find("%S") then
		return { kind = "blank", indent = indent, content_col = indent }
	end

	local hashes = line:match("^(#+)%s+%S")
	if hashes then
		local n = #hashes
		return {
			kind = T.HEADING,
			section = true,
			heading = n,
			level = section_level(T.HEADING, n),
			text = section_text(line, T.HEADING),
			indent = 0,
			content_col = #line:match("^#+%s+"),
		}
	end

	if line:match("^@@") then
		return { kind = T.ARTICLE, indent = 0, content_col = 2, text = trim(line:sub(3)) }
	end
	if line:match(TAG_LINE) then
		return { kind = T.TAG, indent = 0, content_col = 1 }
	end

	-- "---": a rule, a separator (a slide break in a deck)
	if line:match("^%-%-%-+%s*$") then
		return { kind = "rule", indent = 0, content_col = 0 }
	end

	-- "[^1]: text", "[^Smith, 2020]: text" (the colon may go: "[^Smith,
	-- 2020] Smith, J. (2020) …", or the id alone on its line)
	local fid, after = line:match("^%[%^(" .. FOOTNOTE_ID .. ")%]()")
	if fid then
		local rest = line:sub(after)
		local sep = rest:match("^:%s*") or (rest == "" and "") or rest:match("^%s+")
		if sep then
			return { kind = "footnote", id = fid, indent = 0, content_col = after - 1 + #sep }
		end
	end

	if line:match("^%s*|") and count(line, "|") > 1 then
		local separator = line:match("^%s*|[|%-:%s]*|%s*$") ~= nil and line:find("-", 1, true) ~= nil
		return { kind = "table", separator = separator, indent = indent, content_col = indent }
	end
	if line:match("^%s*>%s") then
		return { kind = "quote", indent = indent, content_col = #line:match("^%s*>%s*") }
	end

	local item = M.item(line)
	if item then
		return { kind = "item", indent = indent, item = item, content_col = item.content_col }
	end

	-- "Title:::" (unindented): a bold heading; "Label::": a label, nested by
	-- its indent. Inline content stops before the colons.
	local _, text, colons = colon_run(line)
	if colons == 3 and indent == 0 then
		return {
			kind = T.BOLD_HEADING,
			section = true,
			level = section_level(T.BOLD_HEADING),
			text = section_text(line, T.BOLD_HEADING),
			indent = 0,
			content_col = 0,
			content_end = #text,
		}
	elseif colons == 2 then
		return {
			kind = T.LABEL,
			section = true,
			level = section_level(T.LABEL, nil, indent),
			text = section_text(line, T.LABEL),
			indent = indent,
			content_col = indent,
			content_end = indent + #text,
		}
	end

	-- "Label:: text", or "Label: text" / "Label:" passing the label rule
	local desc = { kind = "text", indent = indent, content_col = indent }
	local key, kn, n = match_key(line:sub(indent + 1))
	if key and (n == 2 or (M.soft_label(key) and not line:find("%.%s.-:"))) then
		desc.key, desc.key_col = key, indent
		desc.key_len = kn
	end
	return desc
end

-- =============================================================================
-- Documents
-- =============================================================================

local function fence_of(line)
	local indent, fence, info = line:match("^([ \t]*)(```+)(.*)$")
	if not fence then
		indent, fence, info = line:match("^([ \t]*)(~~~+)(.*)$")
	end
	if fence then
		return indent, fence, info
	end
end

--- Parse a whole note. opts.inline = true also fills `inline` on every line
--- (highlighting and export need it; the document tree does not).
--- opts.header: the header to use instead of reading one (a Markdown
--- document's, core/documents: its names, the article on line 1).
function M.parse(lines, opts)
	opts = opts or {}
	local header = opts.header or M.parse_header(lines)
	local out = { version = M.VERSION, header = header, lines = {}, sections = {}, blocks = {}, breaks = {} }

	if header.name_lnum then
		out.sections[1] = {
			lnum = header.name_lnum,
			type = T.ARTICLE,
			level = 0,
			text = header.names[1],
			names = header.names,
		}
	end

	local code, math_block, table_block -- open blocks
	for lnum, line in ipairs(lines) do
		local d

		if code then
			local _, fence, info = fence_of(line)
			if fence and fence:sub(1, 1) == code.char and #fence >= code.len and not info:find("%S") then
				d = { kind = "fence", indent = #line:match("^%s*"), close = true }
				code.block.finish = lnum
				code = nil
			else
				d = { kind = "code", indent = #line:match("^%s*") }
			end
		elseif math_block then
			if line:match("^%s*%$%$%s*$") then
				d = { kind = "math_fence", indent = #line:match("^%s*"), close = true }
				math_block.finish = lnum
				math_block = nil
			else
				d = { kind = "math", indent = #line:match("^%s*") }
			end
		elseif lnum <= header.last_lnum then
			if line:match("^@@") then
				d = { kind = T.ARTICLE, indent = 0, content_col = 2, text = trim(line:sub(3)) }
				if lnum == header.name_lnum then
					d.section, d.level, d.names = true, 0, header.names
				end
			elseif line:find("%S") then
				d = { kind = T.TAG, indent = 0, content_col = 1 }
			else
				d = { kind = "blank", indent = 0, content_col = 0 }
			end
		else
			local indent, fence, info = fence_of(line)
			if fence then
				local block = { kind = "code", start = lnum, finish = #lines, lang = trim(info):match("^(%S*)") }
				out.blocks[#out.blocks + 1] = block
				code = { char = fence:sub(1, 1), len = #fence, block = block }
				d = { kind = "fence", indent = #indent, lang = block.lang }
			elseif line:match("^%s*%$%$%s*$") then
				math_block = { kind = "math", start = lnum, finish = #lines }
				out.blocks[#out.blocks + 1] = math_block
				d = { kind = "math_fence", indent = #line:match("^%s*") }
			else
				d = M.classify(line)
				if d.kind == T.ARTICLE then
					-- "@@Name" outside the header is not an article
					d.text = nil
				elseif d.section then
					out.sections[#out.sections + 1] = { lnum = lnum, type = d.kind, level = d.level, text = d.text }
				elseif d.kind == "rule" then
					out.breaks[#out.breaks + 1] = lnum
				end
			end
		end

		-- Consecutive table rows form one block
		if d.kind == "table" then
			if not table_block then
				table_block = { kind = "table", start = lnum, finish = lnum }
				out.blocks[#out.blocks + 1] = table_block
			end
			table_block.finish = lnum
		else
			table_block = nil
		end

		if opts.inline and d.content_col then
			d.inline = M.inline(line, d.content_col, d.content_end)
		end
		out.lines[lnum] = d
	end

	return out
end

-- =============================================================================
-- Inline spans
-- =============================================================================

local function word_start(line, i)
	if i == 1 then
		return true
	end
	return line:sub(i - 1, i - 1):match("[%s%(%[{\"']") ~= nil
end

local function boundary_after(line, j)
	return j > #line or not line:sub(j, j):match("[%w]")
end

--- Is `target` in "[text](target)" a zortex link, rather than a URL or a
--- file (which keep the Markdown link)? A URL has a scheme (`https:`,
--- `mailto:`) or starts with `www.`. A target with a typed component
--- (`#`, `:`, `*`, `-`, `%`, `>` or `@`, first or after a `/`) is a link,
--- so are "./" links continuing their parent's ([./-Item]). Otherwise a
--- path ("./", "../", "/", "~/") or a name with a file extension
--- ("z/scan.pdf", "notes.md#intro", 'a.png "title"') is a file, and anything else names a
--- note ("Projects", "P/1.4"). app/syntax (IsLinkTarget) is the same.
function M.is_link_target(target)
	local t = trim(target or "")
	if t == "" or t:match("^%a[%w+.%-]*:") or t:match("^www%.") then
		return false
	end
	if t:match("^[#:%*%%>@%-]") or t:match("/[#:%*%%>@%-]") then
		return true
	end
	if t:match("^~?%.?%.?/") then
		return false
	end
	return not (t:match("%.%a%w*$") or t:match("%.%a%w*[#%s]"))
end

-- Each scanner tries to read a span starting at byte i (1-based) and returns
-- the span (0-based columns) or nil.
local scanners = {}

scanners["`"] = function(line, i)
	local ticks = line:match("^`+", i)
	local close = line:find(ticks, i + #ticks, true)
	if close and close > i + #ticks then
		return {
			type = "code",
			s = i - 1,
			e = close + #ticks - 1,
			inner_s = i - 1 + #ticks,
			inner_e = close - 1,
		}
	end
end

scanners["$"] = function(line, i)
	if line:sub(i + 1, i + 1) == "$" then
		local close = line:find("$$", i + 2, true)
		if close and close > i + 2 then
			return { type = "math", display = true, s = i - 1, e = close + 1, inner_s = i + 1, inner_e = close - 1 }
		end
		return nil
	end
	if i > 1 and line:sub(i - 1, i - 1):match("%w") then
		return nil
	end
	local first = line:sub(i + 1, i + 1)
	if first == "" or first:match("[%s%$]") then
		return nil
	end
	local close = line:find("$", i + 1, true)
	while close do
		if not line:sub(close - 1, close - 1):match("%s") and boundary_after(line, close + 1) then
			return { type = "math", display = false, s = i - 1, e = close, inner_s = i, inner_e = close - 1 }
		end
		close = line:find("$", close + 1, true)
	end
end

scanners["!"] = function(line, i)
	if line:sub(i + 1, i + 2) == "@[" then
		-- !@[tags]: the tag search shown in place (a table on the web)
		local span = scanners["@"](line, i + 1)
		if span then
			span.s, span.embed = i - 1, true
		end
		return span
	end
	if line:sub(i + 1, i + 1) ~= "[" then
		return nil
	end
	local alt, target = line:match("^!%[([^%]]*)%]%(([^%)]+)%)", i)
	if alt then
		-- ![alt](target): Markdown's image form; the alt text is optional
		return {
			type = "live_link",
			s = i - 1,
			e = i + #alt + #target + 4,
			definition = target,
			text = alt ~= "" and alt or nil,
			def_s = i + #alt + 3,
		}
	end
	local content = line:match("^!%[([^%]]+)%]", i)
	if content then
		return { type = "live_link", s = i - 1, e = i + #content + 2, definition = content }
	end
end

scanners["@"] = function(line, i)
	if line:sub(i + 1, i + 1) == "[" then
		local content = line:match("^@%[([^%]]+)%]", i)
		if content then
			return { type = "tag_search", s = i - 1, e = i + #content + 2, content = content }
		end
		return nil
	end
	if not word_start(line, i) then
		return nil
	end
	local key = line:match("^@([%w_][%w_%-]*)", i)
	if not key then
		return nil
	end
	local j = i + 1 + #key
	local value = line:match("^%(([^)]*)%)", j)
	if value then
		return { type = "attribute", s = i - 1, e = j + #value + 1, key = key, value = value }
	end
	return { type = "attribute", s = i - 1, e = j - 1, key = key }
end

scanners["["] = function(line, i)
	local fid = line:match("^%[%^(" .. FOOTNOTE_ID .. ")%]", i)
	if fid then
		return { type = "footnote_ref", s = i - 1, e = i + #fid + 2, id = fid }
	end
	local text, url = line:match("^%[([^%]]*)%]%(([^%)]+)%)", i)
	if text then
		if text ~= "" and M.is_link_target(url) then
			-- [text](P/#1.4): a zortex link shown as its text
			return {
				type = "link",
				s = i - 1,
				e = i + #text + #url + 3,
				definition = url,
				text = text,
				def_s = i + #text + 2,
			}
		end
		return { type = "markdown", s = i - 1, e = i + #text + #url + 3, text = text, url = url }
	end
	local content = line:match("^%[([^%]]+)%]", i)
	if content and content:sub(1, 1) ~= "^" and not content:match("^[ xX%-%.]$") then
		return { type = "link", s = i - 1, e = i + #content + 1, definition = content }
	end
end

scanners["h"] = function(line, i)
	local url = line:match("^https?://[^%s%]%)};]+", i)
	if url then
		return { type = "url", s = i - 1, e = i - 1 + #url, url = url }
	end
end

local function emphasis(line, i, marker, kind)
	local n = #marker
	local inner_start = i + n
	local first = line:sub(inner_start, inner_start)
	if first == "" or first:match("[%s%*]") then
		return nil
	end
	local close = line:find(marker, inner_start, true)
	while close do
		local before = line:sub(close - 1, close - 1)
		local after = line:sub(close + n, close + n)
		if close > inner_start and not before:match("%s") and after ~= "*" then
			return {
				type = kind,
				s = i - 1,
				e = close + n - 1,
				inner_s = inner_start - 1,
				inner_e = close - 1,
			}
		end
		close = line:find(marker, close + 1, true)
	end
end

scanners["*"] = function(line, i)
	if line:sub(i + 1, i + 1) == "*" then
		return emphasis(line, i, "**", "bold")
	end
	if i > 1 and line:sub(i - 1, i - 1):match("%w") then
		return nil
	end
	return emphasis(line, i, "*", "italic")
end

local function filepath(line, i)
	if not word_start(line, i) then
		return nil
	end
	local path = line:match("^~/[^%s%]%)]+", i)
		or line:match("^%.%.?/[^%s%]%)]+", i)
		or line:match("^/[%w_~%.%-][^%s%]%)]*", i)
	if path then
		return { type = "filepath", s = i - 1, e = i - 1 + #path, path = path }
	end
end
scanners["~"] = filepath
scanners["."] = filepath
scanners["/"] = filepath

local function time_span(line, i)
	if i > 1 and line:sub(i - 1, i - 1):match("[%w:]") then
		return nil
	end
	local t = line:match("^%d%d?:%d%d", i)
	if t and boundary_after(line, i + #t) and line:sub(i + #t, i + #t) ~= ":" then
		return { type = "time", s = i - 1, e = i - 1 + #t, value = t }
	end
end
for d = 0, 9 do
	scanners[tostring(d)] = time_span
end

--- Inline spans of `line` from 0-based column `from` (default 0) up to
--- 0-based exclusive column `to` (default end of line). Spans never overlap;
--- bold and italic spans carry their own `children`.
function M.inline(line, from, to)
	local spans = {}
	local i = (from or 0) + 1
	local limit = to or #line
	local scan_line = limit < #line and line:sub(1, limit) or line
	while i <= limit do
		local ch = scan_line:sub(i, i)
		local scanner = scanners[ch]
		local span = scanner and scanner(scan_line, i)
		if span then
			if span.type == "bold" or span.type == "italic" then
				span.children = M.inline(scan_line, span.inner_s, span.inner_e)
			end
			spans[#spans + 1] = span
			i = span.e + 1
		else
			i = i + 1
		end
	end
	return spans
end

-- =============================================================================
-- Links
-- =============================================================================

local LINK_TYPES = {
	link = true,
	live_link = true,
	tag_search = true,
	markdown = true,
	footnote_ref = true,
	url = true,
	filepath = true,
	attribute = true,
}

local function walk_spans(spans, fn)
	for _, span in ipairs(spans) do
		fn(span)
		if span.children then
			walk_spans(span.children, fn)
		end
	end
end
M.walk_spans = walk_spans

--- The link-like span covering 0-based column `col`, or nil.
function M.span_at(line, col, spans)
	local found
	walk_spans(spans or M.inline(line), function(span)
		if LINK_TYPES[span.type] and col >= span.s and col < span.e then
			found = span
		end
	end)
	return found
end

--- Every link span (link, live_link) in a line, in order.
function M.links(line, spans)
	local out = {}
	walk_spans(spans or M.inline(line), function(span)
		if span.type == "link" or span.type == "live_link" then
			out[#out + 1] = span
		end
	end)
	return out
end

return M
