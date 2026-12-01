local T = require("helpers")
local syntax = require("zortex.core.syntax")
local Document = require("zortex.core.document")
local notes = require("zortex.core.notes")

T.test("header: names and tags", function()
	local h = syntax.parse_header({ "@@Flipping", "@@Car maintenance", "@Cars", "@P", "", "body" })
	T.eq(h.names, { "Flipping", "Car maintenance" })
	T.eq(h.tags, { "Cars", "P" })
	T.eq(h.name_lnum, 1)
	T.eq(h.last_lnum, 4)
end)

T.test("strip_attributes", function()
	T.eq(syntax.strip_attributes("1.4 - zortex @size(lg) @a(4.1) @p1"), "1.4 - zortex")
	T.eq(syntax.strip_attributes("mail me@example.com"), "mail me@example.com")
end)

T.test("article aliases collapse into one article node", function()
	local doc = Document.from_file(T.fixture("projects.zortex"))
	T.eq(#doc.tree.children, 1)
	local article = doc:article()
	T.eq(article.text, "Projects")
	T.eq(article.names, { "Projects", "P" })
	T.eq(doc:name(), "Projects")
end)

T.test("heading text has no attributes; paths are clean", function()
	local doc = Document.from_file(T.fixture("projects.zortex"))
	local node = doc.tree:find(function(n)
		return n.text == "1.4 - zortex"
	end)
	T.ok(node, "heading found")
	T.eq(node:path_texts(), { "Projects", "1 Programming", "1.4 - zortex" })
	T.eq(node:get_breadcrumb(" › "), "Projects › 1 Programming › 1.4 - zortex")
end)

T.test("labels nest inside headings; headings never nest inside labels", function()
	local doc = Document.from_file(T.fixture("projects.zortex"))
	local zortex = doc.tree:find(function(n)
		return n.text == "1.4 - zortex"
	end)
	local kinds = vim.tbl_map(function(c)
		return c.type .. ":" .. c.text
	end, zortex.children)
	T.eq(kinds, { "label:Notes", "heading:1.4.1 - zortex search" })
end)

T.test("notes index skips archives and orders top-level first", function()
	local files = vim.tbl_map(function(p)
		return vim.fn.fnamemodify(p, ":t")
	end, notes.files())
	T.eq(files, { "areas.zortex", "calendar.zortex", "flipping.zortex", "okr.zortex", "projects.zortex", "day-plan.zortex", "garden.zortex", "resources.zortex" })
	T.eq(#notes.files({ include_archived = true }), 9)
	T.eq(#notes.find_by_tag("p"), 2)
end)

T.test("fold aggregates bottom-up", function()
	local doc = Document.from_file(T.fixture("projects.zortex"))
	local count = doc.tree:fold(function(_, kids)
		local n = 1
		for _, k in ipairs(kids) do
			n = n + k
		end
		return n
	end)
	T.eq(count, 1 + #doc.tree:get_descendants())
end)

T.test("sync tools' conflict copies are not notes", function()
	local fs = require("zortex.utils.filesystem")
	local Config = require("zortex.config")
	local copies = {
		Config.notes_dir .. "projects.sync-conflict-20261015-143000-ABCDEFG.zortex",
		Config.notes_dir .. "z/garden (Trey's conflicted copy 2026-10-15).zortex",
	}
	for _, path in ipairs(copies) do
		vim.fn.writefile({ "@@Projects" }, path)
	end
	local listed = {}
	for _, path in ipairs(fs.find_all_notes()) do
		listed[path] = true
	end
	local found = fs.find_all_notes(nil, { conflicts = true })
	for _, path in ipairs(copies) do
		os.remove(path)
	end
	for _, path in ipairs(copies) do
		T.ok(not listed[path], "conflict copy listed as a note: " .. path)
	end
	T.eq(#found, 2)
	T.ok(listed[Config.notes_dir .. "projects.zortex"], "the note itself is listed")
	T.ok(fs.is_conflict_copy("a.sync-conflict-1-2-X.zortex"))
	T.ok(not fs.is_conflict_copy("sync-conflicts.zortex"))
end)

-- A rule ("---") ends the bold headings and labels above it: what follows
-- belongs to the heading again. Headings carry on past it, and a "---" in a
-- code block is code. (Same note as app/notes TestRuleEndsLabels.)
local RULE_NOTE = {
	"@@Note", -- 1
	"", -- 2
	"# Plan", -- 3
	"Goals:::", -- 4
	"Fitness::", -- 5
	"- run", -- 6
	"  Sub::", -- 7
	"  - stretch", -- 8
	"---", -- 9
	"After the rule", -- 10
	"Next::", -- 11
	"- x", -- 12
	"## Sub heading", -- 13
	"text", -- 14
	"---", -- 15
	"# Two", -- 16
	"Code::", -- 17
	"```", -- 18
	"---", -- 19
	"```", -- 20
	"still in Code", -- 21
}

T.test("a rule ends the bold headings and labels above it, back to the heading", function()
	T.eq(syntax.parse(RULE_NOTE).breaks, { 9, 15 }, "rule lines, not the one in the code block")
	local doc = Document.from_lines(RULE_NOTE, "/tmp/rule.zortex")
	local function range(text)
		local n = doc.tree:find(function(x)
			return x.text == text
		end)
		return { n.start_line, n.end_line }
	end
	T.eq(range("Goals"), { 4, 8 })
	T.eq(range("Fitness"), { 5, 8 })
	T.eq(range("Sub"), { 7, 8 })
	T.eq(doc:node_at(10).text, "Plan", "after the rule: the heading's")
	T.eq(range("Next"), { 11, 12 })
	T.eq(doc:node_at(11).parent.text, "Plan", "a label after the rule is the heading's")
	T.eq(range("Sub heading"), { 13, 15 }, "a rule doesn't end a heading")
	T.eq(range("Plan"), { 3, 15 })
	T.eq(range("Code"), { 17, 21 })
	T.eq(doc:node_at(21).text, "Code")
end)

T.test("folds: a rule closes the bold heading and label folds", function()
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, RULE_NOTE)
	require("zortex.features.folding").update_folds(buf)
	local folds = vim.b[buf].zortex_folds
	T.eq(folds[5], ">3", "label under a bold heading")
	T.eq(folds[9], "1", "the rule is the heading's")
	T.eq(folds[10], "1")
	T.eq(folds[11], ">2", "a label after the rule sits right under the heading")
	vim.api.nvim_buf_delete(buf, { force = true })
end)
