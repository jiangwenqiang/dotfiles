#!/usr/bin/env nvim -l
-- Headless unit tests for nvim/lua/core/java/*, copy formatting and
-- reference detection. Run from the repository root:
--   nvim --headless -u NONE -l nvim/tests/java_test.lua

local script = debug.getinfo(1, "S").source:sub(2)
local test_dir = vim.fn.fnamemodify(script, ":p:h")
local nvim_root = vim.fn.fnamemodify(test_dir, ":h")
package.path = nvim_root .. "/lua/?.lua;" .. nvim_root .. "/lua/?/init.lua;" .. package.path

local lexer = require("core.java.lexer")
local parser = require("core.java.parser")
local reference = require("core.java.reference")
local coordinates = require("core.java.coordinates")
local sources = require("core.java.sources")
local matcher = require("core.java.matcher")
local resolver = require("core.java.resolver")
local actions = require("core.java.actions")
local format = require("core.java.format")
local copy = require("lsp.jdtls.copy")

local passed, failed = 0, 0
local failures = {}

local function fail(msg)
  error(msg, 2)
end

local function assert_eq(actual, expected, msg)
  local same = actual == expected
  if type(actual) == "table" and type(expected) == "table" then
    same = vim.deep_equal(actual, expected)
  end
  if not same then
    fail((msg or "assertion failed") .. ": expected " .. vim.inspect(expected) .. ", got " .. vim.inspect(actual))
  end
end

local function assert_true(value, msg)
  if not value then
    fail(msg or "expected truthy value")
  end
end

local function assert_false(value, msg)
  if value then
    fail(msg or "expected falsey value")
  end
end

local function assert_match(value, pattern, msg)
  if type(value) ~= "string" or not value:match(pattern) then
    fail((msg or "pattern mismatch") .. ": " .. vim.inspect(value) .. " !~ " .. pattern)
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("ok - " .. name)
  else
    failed = failed + 1
    failures[#failures + 1] = name
    print("FAIL - " .. name .. ": " .. tostring(err))
  end
end

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(content)
  f:close()
end

local function token_texts(src)
  local out = {}
  for _, t in ipairs(lexer.tokenize(src)) do
    out[#out + 1] = t.text
  end
  return out
end

local function direct_kinds(node, name)
  local out = {}
  for _, d in ipairs(node.direct[name] or {}) do
    out[#out + 1] = d.kind
  end
  return out
end

local function find_type(parse_result, fqn)
  for _, t in ipairs(parse_result.all_types) do
    if table.concat(t.fqn_segments, ".") == fqn then
      return t
    end
  end
  return nil
end

local function local_positions(parse_result, method, name)
  local out = {}
  for _, d in ipairs(parser.find_local_declarations(parse_result, method, name)) do
    out[#out + 1] = d.row .. ":" .. d.col .. ":" .. d.kind
  end
  return out
end

local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")

-- ---------------------------------------------------------------------------
-- Lexer
-- ---------------------------------------------------------------------------

test("lexer skips comments and literals with accurate positions", function()
  local src = "a // x y\n/* c\nd */ int b = ')' + \"/*not*/\" + \"\"\"\ntext block\n\"\"\";"
  local toks = lexer.tokenize(src)
  local texts = {}
  local kinds = {}
  for _, t in ipairs(toks) do
    texts[#texts + 1] = t.text
    kinds[#kinds + 1] = t.kind
  end
  assert_eq(table.concat(texts, " "), "a int b = '' + \"\" + \"\" ;")
  assert_eq(kinds[5], "literal")
  assert_eq(kinds[7], "literal")
  assert_eq(kinds[9], "literal")
  -- token b is on row 2 (0-based), column 9
  assert_eq(toks[3].text, "b")
  assert_eq(toks[3].row, 2)
  assert_eq(toks[3].col, 9)
end)

test("lexer handles escaped quotes in strings and chars", function()
  local toks = lexer.tokenize('"a\\"b" \'\\\'\' c')
  assert_eq(#toks, 3)
  assert_eq(toks[1].kind, "literal")
  assert_eq(toks[2].kind, "literal")
  assert_eq(toks[3].text, "c")
end)

test("lexer text block with escaped triple quote", function()
  local src = '"""a\\"""b""" x'
  local toks = lexer.tokenize(src)
  assert_eq(#toks, 2)
  assert_eq(toks[1].kind, "literal")
  assert_eq(toks[2].text, "x")
end)

-- ---------------------------------------------------------------------------
-- Parser
-- ---------------------------------------------------------------------------

local parser_src = [[
package com.example;

import java.util.*;

@Ann(value = "a,b", cls = Foo.class)
@Service
public class Outer<T extends Foo<T>> extends Base implements A, B {
  private static final Map<String, List<Integer>> m = new HashMap<String, List<Integer>>(), m2 = new HashMap<>();
  int a = 1 < 2 ? 3 : 4, b[] = {1, 2};
  int shift = 1 >> 2 + 3 << 1, cmp = (a >= b ? 1 : 0) + (a <= b ? 1 : 0);
  Map<String, Integer> g1 = Collections.<String, Integer>emptyList(), g2 = foo < bar ? 1 : 2;
  @Autowired
  private Foo foo;
  Runnable fieldLambda = () -> { int lambdaLocal = 1; };
  Object fieldAnon = new Object() { int anonField; };
  static { int initLocal = 3; }
  public Outer() {}
  public <K, V> Map<K, V> method(@Ann final String arg, int n, List<String> xs) throws IOException, Error {
    int local = 0, other = x < y ? 1 : 2, third[] = {3};
    String[] arr = { "a", "b" };
    for (int i = 0; i < 10; i++) { local += i; }
    for (String s : xs) { Runnable r = () -> { int inner = 0; }; }
    try (var in = open(); InputStream in2 = open2()) {
      if (o instanceof Foo f) {}
    } catch (IOException | RuntimeException e) {}
    switch (o) { case String p -> {} default -> {} }
    java.util.function.Function<String, String> fn = (x, y) -> x;
    java.util.function.Function<String, String> fn2 = x -> x;
    Outer.class.getName();
    Runnable r2 = new Runnable() { public void run() { int anonLocal = 1; } };
    class Local { int lf; void lm(int lp) {} }
    return null;
  }
  enum Color { RED("r"), GREEN { void x() {} }; Color(String s) {} Color() {} }
  record Point(int x, int y) {
    Point { }
    int sum() { return x + y; }
  }
  @interface MyAnn { String value() default "x"; int[] arr() default {1, 2}; }
  interface Inner { void m(); default void d(int q) {} }
}
]]

test("parser extracts package and type tree", function()
  local r = parser.parse(parser_src)
  assert_true(r.ok, r.err)
  assert_eq(table.concat(r.package, "."), "com.example")
  local outer = find_type(r, "com.example.Outer")
  assert_true(outer)
  assert_eq(outer.kind, "class")
  assert_true(find_type(r, "com.example.Outer.Color"))
  assert_true(find_type(r, "com.example.Outer.Point"))
  assert_true(find_type(r, "com.example.Outer.MyAnn"))
  assert_true(find_type(r, "com.example.Outer.Inner"))
  assert_eq(find_type(r, "com.example.Outer.Color").kind, "enum")
  assert_eq(find_type(r, "com.example.Outer.Point").kind, "record")
  assert_eq(find_type(r, "com.example.Outer.MyAnn").kind, "annotation")
  assert_eq(find_type(r, "com.example.Outer.Inner").kind, "interface")
  assert_eq(#r.types, 1, "each top-level declaration appears once")
end)

test("parser collects explicit imports and exact static import owners", function()
  local r = parser.parse(table.concat({
    "package p;",
    "import java.util.List;",
    "import java.util.*;",
    "import static a.B.c;",
    "import static a.B.c;",
    "import static java.util.Collections.emptyList;",
    "import static java.util.Collections.*;",
    "import static a.Outer.Inner.member;",
    "import static Single.member;",
    "import static Only.*;",
    "import static a.B.c.;",
    "class C {}",
  }, "\n"))
  assert_true(r.ok)
  assert_eq(r.imports, { "java.util.List" })
  assert_eq(r.static_import_owners, {
    "a.B",
    "java.util.Collections",
    "a.Outer.Inner",
  })
  assert_eq(r.declared_type_fqns, { "p.C" })
end)

test("parser declared type FQNs cover top-level and nested but not local classes", function()
  local r = parser.parse(table.concat({
    "package p;",
    "class Outer {",
    "  class Inner {}",
    "  void m() { class Local {} }",
    "}",
  }, "\n"))
  assert_true(r.ok)
  assert_eq(r.declared_type_fqns, { "p.Outer", "p.Outer.Inner" })
  assert_eq(r.static_import_owners, {})
end)

test("parser fields handle generics, shifts, comparisons, initializers", function()
  local r = parser.parse(parser_src)
  local outer = find_type(r, "com.example.Outer")
  local names = {}
  for _, f in ipairs(outer.fields) do
    names[f.name] = true
  end
  for _, expected in ipairs({ "m", "m2", "a", "b", "shift", "cmp", "g1", "g2", "foo", "fieldLambda", "fieldAnon" }) do
    assert_true(names[expected], "missing field " .. expected)
  end
  assert_false(names["Integer"], "generic argument leaked as field")
  assert_false(names["List"], "generic argument leaked as field")
  assert_false(names["new"], "initializer leaked as field")
  assert_false(names["lambdaLocal"], "lambda initializer leaked as field")
  assert_false(names["anonField"], "anonymous class field leaked into outer")
  assert_false(names["initLocal"], "initializer block leaked as field")
  assert_eq(direct_kinds(outer, "foo"), { "field" })
  assert_eq(direct_kinds(outer, "fieldLambda"), { "field" })
end)

test("parser methods, constructors, enum, record, annotation members", function()
  local r = parser.parse(parser_src)
  local outer = find_type(r, "com.example.Outer")
  assert_eq(#direct_kinds(outer, "method"), 1)
  assert_eq(#direct_kinds(outer, "Outer"), 1)
  assert_eq(#outer.methods, 2)
  local method = outer.direct.method[1].ref
  assert_eq(#method.params, 3)
  assert_eq(method.params[1].name, "arg")
  assert_eq(method.params[2].name, "n")
  assert_eq(method.params[3].name, "xs")
  assert_true(method.body_start ~= nil)
  local color = find_type(r, "com.example.Outer.Color")
  assert_eq(direct_kinds(color, "RED"), { "enum_constant" })
  assert_eq(direct_kinds(color, "GREEN"), { "enum_constant" })
  local point = find_type(r, "com.example.Outer.Point")
  assert_eq(direct_kinds(point, "x"), { "record_component" })
  assert_eq(direct_kinds(point, "y"), { "record_component" })
  assert_eq(direct_kinds(point, "Point"), { "method" })
  assert_eq(direct_kinds(point, "sum"), { "method" })
  local ann = find_type(r, "com.example.Outer.MyAnn")
  assert_eq(direct_kinds(ann, "value"), { "method" })
  assert_eq(direct_kinds(ann, "arr"), { "method" })
  local inner = find_type(r, "com.example.Outer.Inner")
  assert_eq(direct_kinds(inner, "m"), { "method" })
  assert_eq(direct_kinds(inner, "d"), { "method" })
end)

test("parser local declarations cover all required forms", function()
  local r = parser.parse(parser_src)
  local outer = find_type(r, "com.example.Outer")
  local method
  for _, m in ipairs(outer.methods) do
    if m.name == "method" then method = m end
  end
  assert_true(method)
  for _, name in ipairs({
    "arg", "n", "xs",
    "local", "other", "third", "arr",
    "i", "s", "inner",
    "in", "in2", "f", "e", "p",
    "fn", "fn2", "x", "y",
  }) do
    local res = parser.find_local_declarations(r, method, name)
    assert_true(#res >= 1, "missing local declaration: " .. name)
  end
  -- anonymous/local class fields and locals must not leak into enclosing method
  assert_eq(#parser.find_local_declarations(r, method, "anonLocal"), 0)
  assert_eq(#parser.find_local_declarations(r, method, "lf"), 0)
  assert_eq(#parser.find_local_declarations(r, method, "lp"), 0)
  assert_eq(#parser.find_local_declarations(r, method, "lambdaLocal"), 0)
  -- x is both parenthesized lambda param and must not be mistaken for y
  assert_eq(#parser.find_local_declarations(r, method, "y") >= 1, true)
  -- classic for condition/update must not produce duplicate i
  local ires = parser.find_local_declarations(r, method, "i")
  assert_eq(#ires, 1)
  local xres = parser.find_local_declarations(r, method, "x")
  assert_true(#xres >= 1)
end)

test("parser does not treat array initializer as anonymous class span", function()
  local r = parser.parse("class O { int field; void m() { int[] a = new int[] { field }; Runnable r = new Runnable() { int x; }; } }\n")
  assert_true(r.ok, r.err)
  local anon = 0
  for _, sp in ipairs(r.extra_spans) do
    if sp.kind == "anonymous" then
      anon = anon + 1
    end
  end
  assert_eq(anon, 1)
end)

test("parser tracks nested anonymous class in constructor arguments", function()
  local src = "class O { void m() { Object x = new Base(new Child() { void f() { int nestedValue = 0; } }) { void g() {} }; } }\n"
  local r = parser.parse(src)
  assert_true(r.ok, r.err)
  local anon = 0
  for _, sp in ipairs(r.extra_spans) do
    if sp.kind == "anonymous" then
      anon = anon + 1
    end
  end
  assert_eq(anon, 2)
  local outer = r.types[1]
  local method = outer and outer.methods[1]
  assert_true(method)
  assert_eq(#parser.find_local_declarations(r, method, "nestedValue"), 0)
end)

test("parser records local and anonymous class spans", function()
  local r = parser.parse(parser_src)
  local kinds = {}
  local names = {}
  for _, sp in ipairs(r.extra_spans) do
    kinds[sp.kind] = (kinds[sp.kind] or 0) + 1
    if sp.kind == "local_type" then
      names[sp.name] = true
    end
  end
  assert_true((kinds.local_type or 0) >= 1)
  assert_eq(names.Local, true)
  assert_true((kinds.anonymous or 0) >= 2) -- field anon + method anon (+ enum constant)
  assert_true((kinds.initializer or 0) >= 1)
  assert_eq(names.MyAnn, nil, "@interface must not be a local type span")
end)

test("parser shadowed locals yield multiple declarations", function()
  local src = [[
package p;
class C {
  void m(int x) {
    int y = 0;
    { int y = 1; int x = 2; }
  }
}
]]
  local r = parser.parse(src)
  assert_true(r.ok)
  local t = find_type(r, "p.C")
  local m = t.methods[1]
  local xres = parser.find_local_declarations(r, m, "x")
  assert_eq(#xres, 2) -- param + inner block local
  local yres = parser.find_local_declarations(r, m, "y")
  assert_eq(#yres, 2)
end)

test("parser rejects unbalanced source without raising", function()
  local ok, r = pcall(parser.parse, "package p; class C { void m() { if (x) { }")
  assert_true(ok)
  assert_false(r.ok)
  assert_true(type(r.err) == "string")
end)

test("parser handles comments/strings that contain braces and keywords", function()
  local src = [[
package p;
class C {
  // class Fake { void fake() {
  /* record R(int x) { */
  String s = "class NotAType { }";
  char c = '{';
  String tb = """
     class InsideTextBlock {}
     """;
  void m() { String x = "}"; }
}
]]
  local r = parser.parse(src)
  assert_true(r.ok, r.err)
  assert_eq(#r.all_types, 1)
  local t = find_type(r, "p.C")
  assert_true(t)
  assert_eq(direct_kinds(t, "m"), { "method" })
end)

-- ---------------------------------------------------------------------------
-- Input parsing and detection
-- ---------------------------------------------------------------------------

test("parse_input handles IDEA hash references", function()
  local ref = reference.parse_input("com.dmall.cx.service.beans.balance.ScatteredBalanceStrategy#balance")
  assert_eq(ref.kind, "hash")
  assert_eq(table.concat(ref.type_segments, "."), "com.dmall.cx.service.beans.balance.ScatteredBalanceStrategy")
  assert_eq(table.concat(ref.member_segments, "."), "balance")

  local ref2 = reference.parse_input(" `pkg.Type#method(java.lang.String, Map<String, List<Integer>>).localVar` ")
  assert_eq(ref2.kind, "hash")
  assert_eq(table.concat(ref2.member_segments, "."), "method.localVar")
  local ref3 = reference.parse_input("pkg.Type#method()")
  assert_eq(table.concat(ref3.member_segments, "."), "method")
end)

test("parse_input handles $ and dot nested type variants", function()
  local ref = reference.parse_input("pkg.Outer$Inner#m")
  local found_literal, found_split = false, false
  for _, v in ipairs(ref.type_variants) do
    local joined = table.concat(v, ".")
    if joined == "pkg.Outer$Inner" then found_literal = true end
    if joined == "pkg.Outer.Inner" then found_split = true end
  end
  assert_true(found_literal)
  assert_true(found_split)
  local ref2 = reference.parse_input("pkg.Outer.Inner#m")
  assert_eq(table.concat(ref2.type_variants[1], "."), "pkg.Outer.Inner")
  local ref3 = reference.parse_input("pkg.Outer.method(String).localVar")
  assert_eq(ref3.kind, "dot")
  assert_eq(table.concat(ref3.raw_segments, "."), "pkg.Outer.method.localVar")
end)

test("parse_input handles path:line and path:line:col", function()
  local ref = reference.parse_input("com/dmall/cx/Foo.java:23")
  assert_eq(ref.kind, "file_line")
  assert_eq(ref.path, "com/dmall/cx/Foo.java")
  assert_eq(ref.line, 23)
  assert_eq(ref.col, nil)
  local ref2 = reference.parse_input("/abs/Foo.java:23:7")
  assert_eq(ref2.path, "/abs/Foo.java")
  assert_eq(ref2.line, 23)
  assert_eq(ref2.col, 7)
  local bad, err = reference.parse_input("Foo.java:0")
  assert_eq(bad, nil)
  assert_match(err or "", "line number")
  local bad2 = reference.parse_input("Foo.java:abc")
  assert_eq(bad2, nil)
end)

test("parse_input rejects malformed references", function()
  assert_eq(reference.parse_input(""), nil)
  assert_eq(reference.parse_input("   "), nil)
  assert_eq(reference.parse_input("pkg.Type#"), nil)
  assert_eq(reference.parse_input("#member"), nil)
  assert_eq(reference.parse_input("pkg.Type#m("), nil)
  assert_eq(reference.parse_input("pkg.Type#m#x"), nil)
  assert_eq(reference.parse_input("com..Foo#m"), nil)
  assert_eq(reference.parse_input("pkg.Type#a..b"), nil)
  assert_eq(reference.parse_input("com..Foo"), nil)
  assert_eq(reference.parse_input(".com.Foo"), nil)
  assert_eq(reference.parse_input("com/dmall/Foo.java"), nil)
  assert_eq(reference.parse_input("single"), nil)
end)

test("is_reference detection predicates", function()
  assert_true(reference.is_reference("com.dmall.Foo"))
  assert_true(reference.is_reference("com.dmall.Foo#bar"))
  assert_true(reference.is_reference("com.dmall.Foo#bar(String).x"))
  assert_true(reference.is_reference("com/dmall/Foo.java:23"))
  assert_true(reference.is_reference("com/dmall/Foo.java:23:4"))
  assert_true(reference.is_reference("foo.bar.baz"))
  assert_true(reference.is_reference("pkg.类型#方法"))
  assert_true(reference.is_reference("pkg.变量1#方法"))
  assert_false(reference.is_reference("pkg.💥"))
  assert_false(reference.is_reference("pkg.💥#m"))
  assert_false(reference.is_reference("pkg.Type#💥"))
  assert_false(reference.is_reference("pkg.✓"))
  -- decimal digits (including non-ASCII) are valid only after an ident start
  local arabic_digit = "\217\161" -- U+0661 ARABIC-INDIC DIGIT ONE
  assert_false(reference.is_reference("pkg." .. arabic_digit))
  assert_false(reference.valid_identifier_segment(arabic_digit .. arabic_digit))
  assert_true(reference.valid_identifier_segment("a" .. arabic_digit))
  local zwnj = "\226\128\140" -- U+200C ZERO WIDTH NON-JOINER (identifier-ignorable)
  assert_false(reference.valid_identifier_segment(zwnj .. "a"))
  assert_true(reference.valid_identifier_segment("a" .. zwnj .. "b"))
  assert_true(reference.is_reference("pkg.a" .. zwnj .. "b#m"))
  assert_true(reference.is_reference("  `pkg.Type#method`  "))
  assert_false(reference.is_reference("pom.xml"))
  assert_false(reference.is_reference("foo.java"))
  assert_false(reference.is_reference("README.md"))
  assert_false(reference.is_reference("com/dmall/Foo.java"))
  assert_false(reference.is_reference("Com.Dmall.Foo Java"))
  assert_false(reference.is_reference("justword"))
  assert_false(reference.is_reference(""))
end)

test("is_unambiguous_reference only accepts # and path:line", function()
  assert_true(reference.is_unambiguous_reference("pkg.Type#member"))
  assert_true(reference.is_unambiguous_reference("com/dmall/Foo.java:23"))
  assert_true(reference.is_unambiguous_reference("/abs/Foo.java:23:4"))
  assert_false(reference.is_unambiguous_reference("pkg.Type.member"))
  assert_false(reference.is_unambiguous_reference("pkg.Type"))
  assert_false(reference.is_unambiguous_reference("pom.xml"))
  assert_false(reference.is_unambiguous_reference("pkg.Type#"))
  assert_false(reference.is_unambiguous_reference("justword"))
end)

test("coordinate conversion uses 1-based codepoints and 0-based bytes", function()
  local line = "a\t\240\159\152\128e\204\129b"
  -- codepoints: a(1), tab(2), emoji(3), e(4), combining(5), b(6)
  assert_eq(coordinates.utf8_cp_len(line), 6)
  assert_eq(coordinates.cp_to_byte_col(line, 1), 0)
  assert_eq(coordinates.cp_to_byte_col(line, 2), 1)
  assert_eq(coordinates.cp_to_byte_col(line, 3), 2)
  assert_eq(coordinates.cp_to_byte_col(line, 4), 6) -- after 4-byte emoji
  assert_eq(coordinates.cp_to_byte_col(line, 5), 7)
  assert_eq(coordinates.cp_to_byte_col(line, 6), 9) -- combining mark is 2 bytes
  assert_eq(coordinates.cp_to_byte_col(line, 7), #line)
  assert_eq(coordinates.cp_to_byte_col(line, 8), nil)
  assert_eq(coordinates.cp_to_byte_col(line, 0), nil)
  for cp = 1, 6 do
    local b = coordinates.cp_to_byte_col(line, cp)
    assert_eq(coordinates.byte_to_cp_col(line, b), cp)
  end
  assert_eq(coordinates.byte_to_cp_col(line, 0), 1)
  assert_eq(coordinates.byte_to_cp_col(line, 9), 6)
  assert_eq(coordinates.byte_to_cp_col(line, #line), 7)
end)

test("LSP coordinate conversion handles UTF-16 surrogates, UTF-8 and UTF-32", function()
  local line = "a\240\159\152\128中b" -- a + emoji(4B/2 UTF-16) + 中(3B) + b = 9 bytes
  assert_eq(#line, 9)
  -- UTF-16 code units
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 0, "utf-16"), 0)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 1, "utf-16"), 1)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 2, "utf-16"), nil)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 3, "utf-16"), 5)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 4, "utf-16"), 8)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 5, "utf-16"), 9)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 6, "utf-16"), nil)
  -- UTF-32 code points
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 0, "utf-32"), 0)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 1, "utf-32"), 1)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 2, "utf-32"), 5)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 3, "utf-32"), 8)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 4, "utf-32"), 9)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 5, "utf-32"), nil)
  -- UTF-8 bytes
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 0, "utf-8"), 0)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 1, "utf-8"), 1)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 2, "utf-8"), nil)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 5, "utf-8"), 5)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 6, "utf-8"), nil)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 8, "utf-8"), 8)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 9, "utf-8"), 9)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 10, "utf-8"), nil)
  -- invalid arguments
  assert_eq(coordinates.lsp_pos_to_byte_col(line, -1, "utf-16"), nil)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 1.5, "utf-16"), nil)
  assert_eq(coordinates.lsp_pos_to_byte_col(line, 1, "utf-7"), nil)
  assert_eq(coordinates.lsp_pos_to_byte_col(nil, 1, "utf-16"), nil)
  -- byte -> LSP character
  assert_eq(coordinates.byte_col_to_lsp_col(line, 0, "utf-16"), 0)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 1, "utf-16"), 1)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 2, "utf-16"), nil)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 5, "utf-16"), 3)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 8, "utf-16"), 4)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 9, "utf-16"), 5)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 10, "utf-16"), nil)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 5, "utf-32"), 2)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 8, "utf-32"), 3)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 9, "utf-32"), 4)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 5, "utf-8"), 5)
  assert_eq(coordinates.byte_col_to_lsp_col(line, 2, "utf-8"), nil)
end)

test("get_source_info enforces max_bytes before cache/parse and caps reads", function()
  local src = "package p; class A {}"
  local reads = 0
  local st = { mtime = 1, size = #src }
  local runtime = {
    stat = function()
      return st
    end,
    read_file = function(_, max_bytes)
      assert_eq(max_bytes, nil)
      reads = reads + 1
      return src
    end,
  }
  sources.reset()
  local first = sources.get_source_info("/tmp/bounded-A.java", { runtime = runtime })
  assert_true(first and first.parse.ok)
  assert_eq(reads, 1)
  local cached = sources.get_source_info("/tmp/bounded-A.java", { runtime = runtime })
  assert_true(cached == first)
  assert_eq(reads, 1, "same file uses cache")
  local too_large, err = sources.get_source_info("/tmp/bounded-A.java", {
    runtime = runtime,
    max_bytes = #src - 1,
  })
  assert_eq(too_large, nil, "oversized cache hit is rejected")
  assert_eq(err, "file too large")
  assert_eq(reads, 1, "oversized stat check is before read")
  local exact = sources.get_source_info("/tmp/bounded-A.java", {
    runtime = runtime,
    max_bytes = #src,
  })
  assert_true(exact == first, "exact boundary is allowed")

  sources.reset()
  local seen_max
  local post_runtime = {
    stat = function()
      return { mtime = 2, size = 1 }
    end,
    read_file = function(_, max_bytes)
      seen_max = max_bytes
      return string.rep("x", 20)
    end,
  }
  local post, post_err = sources.get_source_info("/tmp/bounded-B.java", {
    runtime = post_runtime,
    max_bytes = 5,
  })
  assert_eq(post, nil)
  assert_eq(post_err, "file too large")
  assert_eq(seen_max, 5)
  assert_eq(next(sources.parse_cache), nil, "oversized read is not cached")

  sources.reset()
  local path = tmp .. "/Bounded.java"
  write_file(path, "package p; class B {}\n")
  local actual = assert(io.open(path, "rb")):read("*a")
  local rejected = sources.get_source_info(path, { max_bytes = #actual - 1 })
  assert_eq(rejected, nil)
  sources.reset()
  local allowed = sources.get_source_info(path, { max_bytes = #actual })
  assert_true(allowed and allowed.parse.ok)
end)

-- ---------------------------------------------------------------------------
-- Resolution with temporary fixture repository
-- ---------------------------------------------------------------------------

local repo = tmp .. "/repo"
write_file(repo .. "/pom.xml", "<project/>\n")
write_file(repo .. "/src/com/dmall/cx/biz/beans/dubbo/CxOrderDubboImpl.java", [[
package com.dmall.cx.biz.beans.dubbo;

import java.util.List;

public class CxOrderDubboImpl {
    private String field;
    public void creates() {
        List<String> items = null;
        int 数量 = 1;
        String 中文变量 = "x";
    }
    public void creates(String overload) {
        int items = 0;
        int local = 1;
    }
    public void exposesLocal() {}
    public void usage() {
        int onlyLocal = 2;
    }
}
]])
write_file(repo .. "/src/com/dmall/cx/service/beans/balance/ScatteredBalanceStrategy.java", [[
package com.dmall.cx.service.beans.balance;

public class ScatteredBalanceStrategy {
    public void balance() {
        Runnable r = new Runnable() { public void run() { int anonLocal = 1; } };
    }
    static class Inner {
        void deep() {
            int innerLocal = 3;
        }
    }
    String field;
}
]])
write_file(repo .. "/src/Weird.java", [[
package UPPER.pkg;

class mismatchName {
    int field;
    void method() {
        int local = 1;
    }
}

class NotPublic {
    void thing() {}
}
]])
write_file(repo .. "/src/Overload.java", [[
package com.over.load;

public class Overload {
    void m() {}
    void m(int x) {}
    void shadow() {
        int y = 0;
        { int y = 1; }
    }
}
]])
write_file(repo .. "/a/com/clone/Clone.java", [[
package com.clone;
public class Clone { void go() {} }
]])
write_file(repo .. "/b/com/clone/Clone.java", [[
package com.clone;
public class Clone { void go() {} }
]])
write_file(repo .. "/src/Bad.java", [[
package p;
class Bad {
    void m() {
]])
write_file(repo .. "/src/UnicodeLine.java", [[
package p;
class UnicodeLine {
    void m() {
        /*中文*/ int 变量 = 1;
    }
}
]])
write_file(repo .. "/src/Nested.java", [[
package p;
public class Nested {
    static class Inner {
        void inside() {}
    }
    enum E { A, B }
    record R(int x, int y) {}
    interface I { void im(); }
}
]])

local function fixture_runtime(extra)
  local base = {
    buffer_name = function()
      return repo .. "/src/com/dmall/cx/service/beans/balance/ScatteredBalanceStrategy.java"
    end,
    cwd = function()
      return repo
    end,
    jdtls_roots = function()
      return {}
    end,
    schedule = function(fn)
      fn()
    end,
  }
  if extra then
    for k, v in pairs(extra) do
      base[k] = v
    end
  end
  return base
end

local function resolve_in(input, extra_runtime, extra_opts)
  resolver.reset()
  local opts = { runtime = fixture_runtime(extra_runtime), wait_timeout = 8000 }
  if extra_opts then
    for k, v in pairs(extra_opts) do
      opts[k] = v
    end
  end
  return resolver.resolve_sync(input, opts)
end

local function candidates_summary(res)
  local out = {}
  for _, c in ipairs(res.candidates or {}) do
    out[#out + 1] = c.filename .. ":" .. c.lnum .. ":" .. c.col_cp .. ":" .. c.kind
  end
  return out
end

test("resolve exact examples and local variable chain", function()
  local res = resolve_in("com.dmall.cx.service.beans.balance.ScatteredBalanceStrategy#balance")
  assert_true(res.ok, res.err)
  assert_eq(#res.candidates, 1)
  assert_eq(res.candidates[1].kind, "method")
  assert_match(res.candidates[1].filename, "ScatteredBalanceStrategy%.java$")
  assert_eq(res.candidates[1].lnum, 4)

  local res2 = resolve_in("com.dmall.cx.zhizhi.fake#nope")
  -- intentionally nonexistent type gives not_found, not a crash
  assert_false(res2.ok)
  assert_eq(res2.kind, "not_found")

  local res3 = resolve_in("com.dmall.cx.biz.beans.dubbo.CxOrderDubboImpl.creates.items")
  assert_true(res3.ok, res3.err)
  assert_eq(#res3.candidates, 2) -- overload creates() and creates(String)
  local res4 = resolve_in("com.dmall.cx.biz.beans.dubbo.CxOrderDubboImpl#creates.items")
  assert_true(res4.ok, res4.err)
  assert_eq(#res4.candidates, 2)
  for _, c in ipairs(res4.candidates) do
    assert_eq(c.kind, "local")
  end
end)

test("resolve dot FQN type, field, method, local and exact examples", function()
  local res = resolve_in("com.dmall.cx.service.beans.balance.ScatteredBalanceStrategy")
  assert_true(res.ok, res.err)
  assert_eq(#res.candidates, 1)
  assert_eq(res.candidates[1].kind, "type")
  assert_eq(res.candidates[1].lnum, 3)

  local field = resolve_in("com.dmall.cx.service.beans.balance.ScatteredBalanceStrategy.field")
  assert_true(field.ok, field.err)
  assert_eq(#field.candidates, 1)
  assert_eq(field.candidates[1].kind, "field")

  local hash_field = resolve_in("com.dmall.cx.service.beans.balance.ScatteredBalanceStrategy#field")
  assert_true(hash_field.ok, hash_field.err)
  assert_eq(#hash_field.candidates, 1)
  assert_eq(hash_field.candidates[1].kind, "field")

  local localv = resolve_in("com.dmall.cx.service.beans.balance.ScatteredBalanceStrategy#Inner.deep.innerLocal")
  assert_true(localv.ok, localv.err)
  assert_eq(#localv.candidates, 1)
  assert_eq(localv.candidates[1].kind, "local")
end)

test("resolve from a Maven module searches sibling modules in the enclosing repo", function()
  local multi = tmp .. "/multi"
  write_file(multi .. "/pom.xml", "<project/>\n")
  write_file(multi .. "/module-a/pom.xml", "<project/>\n")
  write_file(multi .. "/module-a/src/p/A.java", [[
package p;
public class A { void go() {} }
]])
  write_file(multi .. "/module-b/pom.xml", "<project/>\n")
  write_file(multi .. "/module-b/src/p/B.java", [[
package p;
public class B {
  private final Runnable worker;
  B(Runnable worker) { this.worker = worker; }
}
]])
  local res = resolve_in("p.B#worker", {
    buffer_name = function()
      return multi .. "/module-a/src/p/A.java"
    end,
    cwd = function()
      return multi .. "/module-a"
    end,
    jdtls_roots = function()
      return {}
    end,
  })
  assert_true(res.ok, res.err)
  assert_eq(#res.candidates, 1)
  assert_eq(res.candidates[1].kind, "field")
  assert_match(res.candidates[1].filename, "module%-b/src/p/B%.java$")
end)

test("resolve handles non-public/mismatched filename via content search fallback", function()
  local res = resolve_in("UPPER.pkg.mismatchName#method")
  assert_true(res.ok, res.err)
  assert_eq(#res.candidates, 1)
  assert_match(res.candidates[1].filename, "Weird%.java$")
  local res2 = resolve_in("UPPER.pkg.NotPublic#thing")
  assert_true(res2.ok, res2.err)
  assert_eq(#res2.candidates, 1)
end)

test("resolve nested types with dot/$ and member traversal", function()
  local h = resolve_in("p.Outer#Inner") -- nonexistent outer => not found
  assert_false(h.ok)
  local a = resolve_in("p.Nested#Inner")
  assert_true(a.ok, a.err)
  assert_eq(a.candidates[1].kind, "type")
  local b = resolve_in("p.Nested.Inner#inside")
  assert_true(b.ok, b.err)
  assert_eq(b.candidates[1].kind, "method")
  local c = resolve_in("p.Nested$Inner.inside")
  assert_true(c.ok, c.err)
  assert_eq(c.candidates[1].kind, "method")
  local d = resolve_in("p.Nested#E#A")
  assert_false(d.ok) -- invalid input syntax
  local e = resolve_in("p.Nested#E.A")
  assert_true(e.ok, e.err)
  assert_eq(e.candidates[1].kind, "enum_constant")
  local e2 = resolve_in("p.Nested#E.A.extra")
  assert_false(e2.ok) -- enum constant is terminal; no traversal
  local f = resolve_in("p.Nested#R.x")
  assert_true(f.ok, f.err)
  assert_eq(f.candidates[1].kind, "record_component")
  local g = resolve_in("p.Nested#I.im")
  assert_true(g.ok, g.err)
  assert_eq(g.candidates[1].kind, "method")
end)

test("resolve overloads, duplicate clones, and shadowed locals", function()
  local ov = resolve_in("com.over.load.Overload#m")
  assert_true(ov.ok, ov.err)
  assert_eq(#ov.candidates, 2)
  assert_true(ov.candidates[1].lnum ~= ov.candidates[2].lnum)

  local clones = resolve_in("com.clone.Clone#go")
  assert_true(clones.ok, clones.err)
  assert_eq(#clones.candidates, 2)
  local files = {}
  for _, c in ipairs(clones.candidates) do
    files[c.filename] = true
  end
  assert_true(files[repo .. "/a/com/clone/Clone.java"])
  assert_true(files[repo .. "/b/com/clone/Clone.java"])

  local sh = resolve_in("com.over.load.Overload#shadow.y")
  assert_true(sh.ok, sh.err)
  assert_eq(#sh.candidates, 2)
end)

test("resolve rejects member chains through fields/locals/nested deeper than allowed", function()
  local field_chain = resolve_in("com.dmall.cx.service.beans.balance.ScatteredBalanceStrategy#field.something")
  assert_false(field_chain.ok)
  assert_eq(field_chain.kind, "not_found")

  local local_chain = resolve_in("com.dmall.cx.service.beans.balance.ScatteredBalanceStrategy#Inner.deep.innerLocal.more")
  assert_false(local_chain.ok)
  assert_eq(local_chain.kind, "not_found")

  local nested_ok = resolve_in("p.Nested#Inner.inside")
  assert_true(nested_ok.ok)
  -- nested type followed by a non-member rejected
  local nested_bad = resolve_in("p.Nested#Inner.nope")
  assert_false(nested_bad.ok)
end)

test("resolve method parameter lists are stripped", function()
  local a = resolve_in("com.over.load.Overload#m(int)")
  assert_true(a.ok, a.err)
  assert_eq(#a.candidates, 2)
  local b = resolve_in("com.over.load.Overload#m(java.lang.String, java.util.Map<String, java.util.List<Integer>>)")
  assert_true(b.ok, b.err)
  assert_eq(#b.candidates, 2)
  local c = resolve_in("com.over.load.Overload#m(int).nonexistent")
  assert_false(c.ok)
end)

test("resolve path suffix, absolute path, missing absolute, and path boundary", function()
  local rel = resolve_in("com/dmall/cx/service/beans/balance/ScatteredBalanceStrategy.java:4")
  assert_true(rel.ok, rel.err)
  assert_eq(#rel.candidates, 1)
  assert_eq(rel.candidates[1].lnum, 4)
  assert_eq(rel.candidates[1].col_cp, 1)

  local relcol = resolve_in("com/dmall/cx/service/beans/balance/ScatteredBalanceStrategy.java:4:17")
  assert_true(relcol.ok, relcol.err)
  assert_eq(relcol.candidates[1].col_cp, 17)
  assert_eq(relcol.candidates[1].col_byte, 16)

  local abs = resolve_in(repo .. "/src/com/dmall/cx/service/beans/balance/ScatteredBalanceStrategy.java:4:17")
  assert_true(abs.ok, abs.err)
  assert_eq(abs.candidates[1].lnum, 4)
  assert_eq(abs.candidates[1].col_cp, 17)

  local missing_abs = resolve_in("/tmp/does-not-exist/com/dmall/cx/service/beans/balance/ScatteredBalanceStrategy.java:4")
  assert_false(missing_abs.ok)
  assert_eq(missing_abs.kind, "not_found")

  local bad_boundary = resolve_in("om/dmall/cx/service/beans/balance/ScatteredBalanceStrategy.java:4")
  assert_false(bad_boundary.ok)

  -- absolute missing path must not suffix-match even though repo has a file
  -- with that suffix: verify by requesting a fake root prefix.
  local missing_abs2 = resolve_in("/tmp/other/com/dmall/cx/service/beans/balance/ScatteredBalanceStrategy.java:4")
  assert_false(missing_abs2.ok)
  assert_eq(missing_abs2.kind, "not_found")
end)

test("resolve relative path normalizes dot segments and skips out-of-range duplicate", function()
  local r1 = tmp .. "/relmulti/root1"
  local r2 = tmp .. "/relmulti/root2"
  write_file(r1 .. "/pom.xml", "<project/>\n")
  write_file(r2 .. "/pom.xml", "<project/>\n")
  write_file(r1 .. "/src/p/A.java", "package p;\nclass A {}\n")
  write_file(r1 .. "/src/p/Short.java", "package p;\nclass Short {}\n")
  write_file(r2 .. "/src/p/Short.java", [[
package p;
class Short {
  void m() {}
  int field;
}
]])
  local function resolve_rel(input)
    resolver.reset()
    return resolver.resolve_sync(input, {
      runtime = {
        buffer_name = function()
          return r1 .. "/src/p/A.java"
        end,
        cwd = function()
          return r1
        end,
        jdtls_roots = function()
          return { r2 }
        end,
        schedule = function(fn)
          fn()
        end,
      },
      wait_timeout = 5000,
    })
  end

  local normalized = resolve_rel("src/../src/p/A.java:2")
  assert_true(normalized.ok, normalized.err)
  assert_eq(#normalized.candidates, 1)
  assert_eq(normalized.candidates[1].filename, sources.normalize_path(r1 .. "/src/p/A.java"))
  assert_eq(normalized.candidates[1].lnum, 2)

  local duplicate = resolve_rel("src/p/Short.java:4")
  assert_true(duplicate.ok, duplicate.err)
  assert_eq(#duplicate.candidates, 1)
  assert_eq(duplicate.candidates[1].filename, sources.normalize_path(r2 .. "/src/p/Short.java"))
  assert_eq(duplicate.candidates[1].lnum, 4)
end)

test("resolve bounds validation reports errors instead of clamping", function()
  local line = resolve_in("com/dmall/cx/service/beans/balance/ScatteredBalanceStrategy.java:999")
  assert_false(line.ok)
  assert_eq(line.kind, "out_of_range")
  assert_match(line.err, "line 999 out of range")

  local col = resolve_in("com/dmall/cx/service/beans/balance/ScatteredBalanceStrategy.java:4:999")
  assert_false(col.ok)
  assert_eq(col.kind, "out_of_range")
  assert_match(col.err, "column 999 out of range")

  local abs_bad = resolve_in(repo .. "/src/UnicodeLine.java:1:999")
  assert_false(abs_bad.ok)
  assert_match(abs_bad.err, "column")
end)

test("unicode declaration columns and display round-trip", function()
  local res = resolve_in("p.UnicodeLine#m.变量")
  assert_true(res.ok, res.err)
  local cand = res.candidates[1]
  assert_eq(cand.lnum, 4)
  -- line: `        /*中文*/ int 变量 = 1;`
  assert_eq(cand.col_cp, 20)
  assert_eq(cand.col_byte, 23)
  assert_true(cand.col_byte > cand.col_cp - 1)
  assert_match(cand.display, "UnicodeLine%.java:4:20 %[local%]")

  local parts = {}
  for p in cand.display:gmatch("([^%s]+)") do
    parts[#parts + 1] = p
  end
  local path_colon_line_col = parts[1]
  assert_match(path_colon_line_col, "UnicodeLine%.java:4:20$")
  local rel_path = path_colon_line_col:gsub("^.*/src/", "src/")
  local round = resolve_in(rel_path)
  assert_true(round.ok, round.err)
  assert_eq(round.candidates[1].lnum, cand.lnum)
  assert_eq(round.candidates[1].col_cp, cand.col_cp)
  assert_eq(round.candidates[1].col_byte, cand.col_byte)
end)

test("resolve parse failure is distinct from not found", function()
  local res = resolve_in("p.Bad#m")
  assert_false(res.ok)
  assert_eq(res.kind, "parse_error")
  assert_true((res.parse_failures or 0) >= 1)
  assert_match(res.err, "could not be parsed")

  local nf = resolve_in("p.Nope#m")
  assert_false(nf.ok)
  assert_eq(nf.kind, "not_found")
  assert_match(nf.err, "No Java reference found")
end)

test("candidate cap notifies too_many and does not return file-only entries", function()
  local cap_root = tmp .. "/cap"
  write_file(cap_root .. "/pom.xml", "<project/>")
  for i = 1, 205 do
    write_file(cap_root .. "/d" .. i .. "/Many.java", "package p" .. i .. "; class Many { void m() {} }\n")
  end
  resolver.reset()
  local runtime = {
    buffer_name = function()
      return cap_root .. "/x.java"
    end,
    cwd = function()
      return cap_root
    end,
    jdtls_roots = function()
      return {}
    end,
    schedule = function(fn)
      fn()
    end,
  }
  local res = resolver.resolve_sync("p1.Many#m", { runtime = runtime, wait_timeout = 8000 })
  assert_false(res.ok)
  assert_eq(res.kind, "too_many")
  assert_match(res.err, "Too many candidate files")
  assert_eq(res.candidates, nil)
end)

test("get_roots dedupes, normalizes, drops contained roots and preserves priority", function()
  local d = {
    buffer_name = function()
      return repo .. "/src/A.java"
    end,
    cwd = function()
      return repo
    end,
    jdtls_roots = function()
      return { repo .. "/sub", repo .. "/", repo }
    end,
    stat = function(p)
      if p == repo .. "/pom.xml" then
        return { type = "file" }
      end
      if p == repo .. "/sub/pom.xml" then
        return { type = "file" }
      end
      return nil
    end,
  }
  resolver.reset()
  local roots = sources.get_roots({ runtime = d })
  -- sub is contained in repo and dropped; repo deduped to one entry
  assert_eq(#roots, 1)
  assert_eq(roots[1], sources.normalize_path(repo))
end)

-- ---------------------------------------------------------------------------
-- Copy formatting
-- ---------------------------------------------------------------------------

local copy_src = [[
package com.example;
import java.util.List;

public class Outer {
  int field;
  static { int initLocal = 0; }
  { int instanceInit = 0; }
  void method(@Ann String arg) {
    int local = 0;
    Runnable r = new Runnable() { public void run() { int anon = 1; } };
    class Local { int lf; }
    Inner in = new Inner();
  }
  Object make() {
    return new Base(field) { public void run() { int anonCtor = 1; } };
  }
  int[] makeArray() { return new int[] { field }; }
  Object makeNested() { return new Base(new Child() { int value = 0; }) { int outer = 0; }; }
  static class Inner {
    void nestedMethod() { int nl = 2; }
  }
  enum Color { RED; }
  record Point(int x, int y) { }
  @interface Ann { String value(); }
}
]]

local function find_cursor(src, needle, nth)
  nth = nth or 1
  local count = 0
  local start = 1
  while true do
    local i = src:find(needle, start, true)
    if not i then
      error("needle not found: " .. needle)
    end
    count = count + 1
    if count == nth then
      local before = src:sub(1, i - 1)
      local row = 1
      local last_nl = 0
      for p in before:gmatch("()\n") do
        row = row + 1
        last_nl = p
      end
      return { lnum = row, col = i - 1 - last_nl }
    end
    start = i + 1
  end
end

local function format_at(src, needle, nth, result)
  local cur = find_cursor(src, needle, nth)
  local ctx = format.compute_context(src, cur)
  local formatted = format.format_reference(result, ctx.type_fqn, ctx.type_ast, {
    in_local_or_anon = ctx.in_local_or_anon,
  }, { parse_result = ctx.parse_result })
  return formatted, ctx
end

test("copy formats anonymous constructor arguments in enclosing scope", function()
  local f, ctx = format_at(copy_src, "field) {", 1, "com.example.Outer#field")
  assert_eq(ctx.in_local_or_anon, false)
  assert_eq(f, "com.example.Outer#field")
  local inside, inside_ctx = format_at(copy_src, "anonCtor = 1", 1, "com.example.Outer#field")
  assert_eq(inside_ctx.in_local_or_anon, true)
  assert_eq(inside, "com.example.Outer#field")
end)

test("copy treats nested anonymous class constructor arguments as anonymous", function()
  local inner, inner_ctx = format_at(copy_src, "value = 0", 1, "com.example.Outer#value")
  assert_eq(inner_ctx.in_local_or_anon, true)
  assert_eq(inner, "com.example.Outer#value")
  local outer, outer_ctx = format_at(copy_src, "outer = 0", 1, "com.example.Outer#outer")
  assert_eq(outer_ctx.in_local_or_anon, true)
  assert_eq(outer, "com.example.Outer#outer")
end)

test("copy formats array initializer expressions in enclosing scope", function()
  local f, ctx = format_at(copy_src, "field };", 1, "com.example.Outer#field")
  assert_eq(ctx.in_local_or_anon, false)
  assert_eq(f, "com.example.Outer#field")
end)

test("copy formats direct members inside initializer blocks", function()
  local static_init, static_ctx = format_at(copy_src, "initLocal = 0", 1, "com.example.Outer.field")
  assert_eq(static_ctx.in_local_or_anon, false)
  assert_eq(static_init, "com.example.Outer#field")
  local instance_init, instance_ctx = format_at(copy_src, "instanceInit = 0", 1, "com.example.Outer.field")
  assert_eq(instance_ctx.in_local_or_anon, false)
  assert_eq(instance_init, "com.example.Outer#field")
end)

test("copy formats direct members into IDEA # style", function()
  local f, ctx = format_at(copy_src, "Outer {", 1, "com.example.Outer")
  assert_eq(ctx.type_fqn, "com.example.Outer")
  assert_eq(f, "com.example.Outer")
  assert_eq(select(1, format_at(copy_src, "field;", 1, "com.example.Outer.field")), "com.example.Outer#field")
  assert_eq(select(1, format_at(copy_src, "method(", 1, "com.example.Outer.method")), "com.example.Outer#method")
  assert_eq(select(1, format_at(copy_src, "local = 0", 1, "com.example.Outer.method.local")), "com.example.Outer#method.local")
  assert_eq(select(1, format_at(copy_src, "arg)", 1, "com.example.Outer.method.arg")), "com.example.Outer#method.arg")
end)

test("copy nested types", function()
  -- inside Inner
  local f = format_at(copy_src, "nestedMethod()", 1, "com.example.Outer.Inner.nestedMethod")
  assert_eq(f, "com.example.Outer.Inner#nestedMethod")
  local fl = format_at(copy_src, "nl = 2", 1, "com.example.Outer.Inner.nestedMethod.nl")
  assert_eq(fl, "com.example.Outer.Inner#nestedMethod.nl")

  -- usage of nested type inside Outer: direct nested member of Outer
  local nested_cur = find_cursor(copy_src, "Inner in =", 1)
  local nested_ctx = format.compute_context(copy_src, nested_cur)
  local nested_cursor_ctx = { in_local_or_anon = nested_ctx.in_local_or_anon }
  local nested_context = { parse_result = nested_ctx.parse_result }
  assert_eq(
    format.format_reference(
      "com.example.Outer.Inner",
      nested_ctx.type_fqn,
      nested_ctx.type_ast,
      nested_cursor_ctx,
      nested_context
    ),
    "com.example.Outer#Inner"
  )
  -- Nested type declared in the current file provides an exact FQN boundary.
  assert_eq(
    format.format_reference(
      "com.example.Outer.Inner.nestedMethod",
      nested_ctx.type_fqn,
      nested_ctx.type_ast,
      nested_cursor_ctx,
      nested_context
    ),
    "com.example.Outer.Inner#nestedMethod"
  )
  -- Deeper chains stay in dot form.
  assert_eq(
    format.format_reference(
      "com.example.Outer.Inner.nestedMethod.nl",
      nested_ctx.type_fqn,
      nested_ctx.type_ast,
      nested_cursor_ctx,
      nested_context
    ),
    "com.example.Outer.Inner.nestedMethod.nl"
  )
  -- direct nested type member via parser AST (cursor in Outer on usage)
  local fc = format_at(copy_src, "Inner in =", 1, "com.example.Outer.Inner")
  assert_eq(fc, "com.example.Outer#Inner")
end)

test("copy enum constants, record components, annotation elements", function()
  assert_eq(select(1, format_at(copy_src, "RED;", 1, "com.example.Outer.Color.RED")), "com.example.Outer.Color#RED")
  assert_eq(select(1, format_at(copy_src, "int x, int y", 1, "com.example.Outer.Point.x")), "com.example.Outer.Point#x")
  assert_eq(select(1, format_at(copy_src, "value();", 1, "com.example.Outer.Ann.value")), "com.example.Outer.Ann#value")
end)

test("copy falls back for local/anonymous classes, external, inherited and package/import", function()
  assert_eq(select(1, format_at(copy_src, "anon = 1", 1, "com.example.Outer.method.anon")), "com.example.Outer.method.anon")
  assert_eq(select(1, format_at(copy_src, "lf;", 1, "com.example.Outer.method.lf")), "com.example.Outer.method.lf")
  -- external/imported element on import line (no enclosing type)
  local imp_cur = find_cursor(copy_src, "java.util.List", 1)
  local imp_ctx = format.compute_context(copy_src, imp_cur)
  assert_eq(imp_ctx.type_fqn, "")
  assert_eq(format.format_reference("java.util.List", imp_ctx.type_fqn, imp_ctx.type_ast, nil), "java.util.List")
  -- inherited/external element inside type whose member is not direct
  local inherited = format_at(copy_src, "local = 0", 1, "com.example.Outer.inheritedMethod")
  assert_eq(inherited, "com.example.Outer.inheritedMethod")
  -- field traversal chain cannot be #-encoded from jdtls result
  local field_chain = format_at(copy_src, "field;", 1, "com.example.Outer.field.child")
  assert_eq(field_chain, "com.example.Outer.field.child")
  -- method local not actually declared
  local fake_local = format_at(copy_src, "local = 0", 1, "com.example.Outer.method.notDeclared")
  assert_eq(fake_local, "com.example.Outer.method.notDeclared")
end)

test("copy exact-FQN evidence formats imports, static owners and declarations", function()
  assert_eq(select(1, format_at(copy_src, "local = 0", 1, "java.util.List.add")), "java.util.List#add")
  assert_eq(select(1, format_at(copy_src, "local = 0", 1, "java.util.List.Inner.add")), "java.util.List.Inner.add")
  assert_eq(select(1, format_at(copy_src, "local = 0", 1, "java.util.ListExtra.add")), "java.util.ListExtra.add")
  assert_eq(select(1, format_at(copy_src, "anon = 1", 1, "java.util.List.add")), "java.util.List.add")

  local imported = [[
package p;
import a.B;
import a.B.C;
import static q.Helper.member;
import static r.Util.*;
class Host { void m() { int local = 0; } }
]]
  local cur = find_cursor(imported, "local = 0", 1)
  local ctx = format.compute_context(imported, cur)
  local function resolve(result)
    return format.resolve_reference(result, ctx.type_fqn, ctx.type_ast, {
      in_local_or_anon = ctx.in_local_or_anon,
    }, { parse_result = ctx.parse_result })
  end
  local exact = resolve("a.B.C")
  assert_eq(exact.formatted, "a.B.C")
  assert_true(exact.resolved)
  assert_eq(exact.type_fqn, "a.B.C")
  assert_eq(exact.suffix, "")
  local prefixed = resolve("a.B.C.member")
  assert_eq(prefixed.formatted, "a.B.C#member")
  assert_true(prefixed.resolved)
  assert_eq(resolve("a.B.member").formatted, "a.B#member")
  assert_eq(resolve("q.Helper.member").formatted, "q.Helper#member")
  assert_eq(resolve("r.Util.helper").formatted, "r.Util#helper")
  assert_eq(resolve("q.Helper").formatted, "q.Helper")
  assert_eq(resolve("r.Util.helper.deep").formatted, "r.Util.helper.deep")
  assert_false(resolve("r.Util.helper.deep").resolved)

  local declared = [[
package p;
class Helper { void method() {} void run() {} }
class Caller { void m() { int local = 0; } }
]]
  local dcur = find_cursor(declared, "local = 0", 1)
  local dctx = format.compute_context(declared, dcur)
  local dres = format.resolve_reference("p.Helper.method", dctx.type_fqn, dctx.type_ast, {
    in_local_or_anon = dctx.in_local_or_anon,
  }, { parse_result = dctx.parse_result })
  assert_eq(dres.formatted, "p.Helper#method")
  assert_true(dres.resolved)
  local dctx2 = format.compute_context_from_parse(dctx.parse_result, dcur)
  assert_eq(dctx2.type_fqn, dctx.type_fqn)

  -- default package exact declared FQN
  local default_src = "class Helper {} class Host { void m() { int local = 0; } }"
  local def_cur = find_cursor(default_src, "local = 0", 1)
  local def_ctx = format.compute_context(default_src, def_cur)
  assert_eq(def_ctx.type_fqn, "Host")
  assert_eq(
    format.resolve_reference("Helper.run", def_ctx.type_fqn, def_ctx.type_ast, {
      in_local_or_anon = def_ctx.in_local_or_anon,
    }, { parse_result = def_ctx.parse_result }).formatted,
    "Helper#run"
  )
end)

test("copy does not use simple names, qualified chains, wildcards or subpackages as proof", function()
  local qualified = [[
package p;
import A.B.*;
class Host {
  q.Helper helper;
  A.B value;
  void m() { X x = null; int local = 0; helper.run(); }
}
]]
  local cur = find_cursor(qualified, "local = 0", 1)
  local ctx = format.compute_context(qualified, cur)
  local function check(result)
    local r = format.resolve_reference(result, ctx.type_fqn, ctx.type_ast, {
      in_local_or_anon = ctx.in_local_or_anon,
    }, { parse_result = ctx.parse_result })
    assert_eq(r.formatted, result)
    assert_false(r.resolved)
    assert_false(r.semantic_declined)
    return r
  end
  check("q.Helper.method")
  check("A.B.X")
  check("p.Host.missing")

  local same_pkg = [[
package com.example;
class Handler {
  private CxPoItemSetBean bean;
  void handle() { bean.setsManual(); CxLocalVar localVar = null; localVar.run(); new CxCreated().go(); }
}
]]
  local scur = find_cursor(same_pkg, "setsManual", 1)
  local sctx = format.compute_context(same_pkg, scur)
  assert_eq(
    format.resolve_reference("com.example.CxPoItemSetBean.setsManual", sctx.type_fqn, sctx.type_ast, {
      in_local_or_anon = sctx.in_local_or_anon,
    }, { parse_result = sctx.parse_result }).formatted,
    "com.example.CxPoItemSetBean.setsManual"
  )
end)

test("copy parse failures and local/anonymous cursors fail closed", function()
  local broken = [[
package p;
import q.Helper;
class Host {
  void m() {
    Object o = new Object() {
      void x() {}
]]
  assert_false(parser.parse(broken).ok)
  local cur = find_cursor(broken, "void x", 1)
  local ctx = format.compute_context(broken, cur)
  local r = format.resolve_reference("q.Helper.x", ctx.type_fqn, ctx.type_ast, {
    in_local_or_anon = ctx.in_local_or_anon,
  }, { parse_result = ctx.parse_result })
  assert_eq(r.formatted, "q.Helper.x")
  assert_false(r.resolved)
  assert_true(r.semantic_declined)

  local anon_cur = find_cursor(copy_src, "anon = 1", 1)
  local anon_ctx = format.compute_context(copy_src, anon_cur)
  local ar = format.resolve_reference("com.example.Outer.anon", anon_ctx.type_fqn, anon_ctx.type_ast, {
    in_local_or_anon = anon_ctx.in_local_or_anon,
  }, { parse_result = anon_ctx.parse_result })
  assert_eq(ar.formatted, "com.example.Outer.anon")
  assert_true(ar.semantic_declined)
end)

test("format_from_definition validates direct members and method locals", function()
  local src = [[
package p;
class Helper {
  void run() { int local = 0; int other = 1; }
  void run(int x) {}
  int field;
}
]]
  local parse = parser.parse(src)
  assert_true(parse.ok)
  local lines = coordinates.split_lines(src)
  local function target_for(needle, nth, end_needle, end_nth)
    local s = find_cursor(src, needle, nth)
    local e = end_needle and find_cursor(src, end_needle, end_nth or 1)
    local range_start = { row = s.lnum - 1, col = s.col }
    local range_end
    if e then
      range_end = { row = e.lnum - 1, col = e.col + #end_needle }
    else
      range_end = { row = s.lnum - 1, col = s.col + #needle }
    end
    return {
      parse_result = parse,
      source_lines = lines,
      range_start = range_start,
      range_end = range_end,
    }
  end
  assert_eq(format.format_from_definition("p.Helper.run", { target_for("run", 1) }), "p.Helper#run")
  assert_eq(format.format_from_definition("p.Helper.field", { target_for("field", 1) }), "p.Helper#field")
  assert_eq(format.format_from_definition("p.Helper.run", { target_for("run", 1), target_for("run", 2) }), "p.Helper#run")
  assert_eq(format.format_from_definition("p.Helper.run.local", { target_for("local", 1) }), "p.Helper#run.local")

  -- Range must actually cover the named direct declaration token.
  assert_eq(format.format_from_definition("p.Helper.run", { target_for("field", 1) }), nil)
  -- A range beginning at the token's exclusive end does not contain it.
  local run_cur = find_cursor(src, "run", 1)
  local after_start = { row = run_cur.lnum - 1, col = run_cur.col + #"run" }
  local after_target = {
    parse_result = parse,
    source_lines = lines,
    range_start = after_start,
    range_end = { row = after_start.row, col = after_start.col + 2 },
  }
  assert_eq(format.format_from_definition("p.Helper.run", { after_target }), nil)
  -- A range ending exactly at the token's start is half-open and excludes it.
  local void_cur = find_cursor(src, "void", 1)
  local before_end = {
    parse_result = parse,
    source_lines = lines,
    range_start = { row = void_cur.lnum - 1, col = void_cur.col },
    range_end = { row = run_cur.lnum - 1, col = run_cur.col },
  }
  assert_eq(format.format_from_definition("p.Helper.run", { before_end }), nil)

  -- Two-segment remainder requires a method entry and a contained local declaration.
  assert_eq(format.format_from_definition("p.Helper.field.local", { target_for("local", 1) }), nil)
  assert_eq(format.format_from_definition("p.Helper.run.notDeclared", { target_for("local", 1) }), nil)
  assert_eq(format.format_from_definition("p.Helper.run.local", { target_for("other", 1) }), nil)
  -- Whole target range must stay inside the method's enclosing token boundaries.
  assert_eq(
    format.format_from_definition("p.Helper.run.local", { target_for("local", 1, "field") }),
    nil
  )
  -- Target range start must be inside the method parameter/body span.
  assert_eq(format.format_from_definition("p.Helper.run.local", { target_for("run", 1) }), nil)

  -- Result must be a member of the target type, with one/two valid segments.
  assert_eq(format.format_from_definition("p.Helper", { target_for("field", 1) }), nil)
  assert_eq(format.format_from_definition("q.Helper.run", { target_for("field", 1) }), nil)
  assert_eq(format.format_from_definition("p.Helper.field.extra", { target_for("field", 1) }), nil)
  assert_eq(format.format_from_definition("p.Helper.run.local.extra", { target_for("local", 1) }), nil)
  assert_eq(format.format_from_definition("p.Helper.bad-name", { target_for("field", 1) }), nil)
  assert_eq(format.format_from_definition("", { target_for("field", 1) }), nil)
  assert_eq(format.format_from_definition("p.Helper.field", {}), nil)

  -- Parse-failed target, anonymous/local target and conflicting target types.
  local broken_parse = parser.parse("package p; class Helper { void run() {")
  assert_false(broken_parse.ok)
  local broken_target = target_for("run", 1)
  broken_target.parse_result = broken_parse
  assert_eq(format.format_from_definition("p.Helper.run", { broken_target }), nil)

  local local_src = [[
package p;
class Helper {
  void run() { class Local { void inner() {} } }
}
]]
  local local_parse = parser.parse(local_src)
  local local_lines = coordinates.split_lines(local_src)
  local inner_cur = find_cursor(local_src, "inner", 1)
  local anon_target = {
    parse_result = local_parse,
    source_lines = local_lines,
    range_start = { row = inner_cur.lnum - 1, col = inner_cur.col },
    range_end = { row = inner_cur.lnum - 1, col = inner_cur.col + #"inner" },
  }
  assert_eq(format.format_from_definition("p.Helper.run.inner", { anon_target }), nil)

  local other_src = "package p; class Other { void run() {} }"
  local other_parse = parser.parse(other_src)
  local orun = find_cursor(other_src, "run", 1)
  local other_target = {
    parse_result = other_parse,
    source_lines = coordinates.split_lines(other_src),
    range_start = { row = orun.lnum - 1, col = orun.col },
    range_end = { row = orun.lnum - 1, col = orun.col + #"run" },
  }
  assert_eq(format.format_from_definition("p.Helper.run", { target_for("run", 1), other_target }), nil)
  assert_eq(format.format_from_definition("p.Helper.run", { other_target }), nil)

  local nested_src = [[
package p;
class Outer {
  static class Inner {
    void nested() {}
  }
}
]]
  local nested_parse = parser.parse(nested_src)
  local nested_lines = coordinates.split_lines(nested_src)
  local function nested_target(needle)
    local c = find_cursor(nested_src, needle, 1)
    return {
      parse_result = nested_parse,
      source_lines = nested_lines,
      range_start = { row = c.lnum - 1, col = c.col },
      range_end = { row = c.lnum - 1, col = c.col + #needle },
    }
  end
  assert_eq(
    format.format_from_definition("p.Outer.Inner.nested", { nested_target("nested") }),
    "p.Outer.Inner#nested"
  )
  assert_eq(
    format.format_from_definition("p.Outer.Inner.nested", { nested_target("Inner") }),
    nil
  )
  assert_eq(format.format_from_definition("p.Outer.Inner", { nested_target("Inner") }), nil)
end)

test("compute_context_from_parse matches compute_context without reparsing", function()
  local src = "package p; class Outer { class Inner { void m() { int x = 0; } } }"
  local cur = find_cursor(src, "x = 0", 1)
  local original = parser.parse
  local parse_count = 0
  parser.parse = function(s)
    parse_count = parse_count + 1
    return original(s)
  end
  local ok, err = pcall(function()
    local a = format.compute_context(src, cur)
    assert_eq(parse_count, 1)
    local b = format.compute_context_from_parse(a.parse_result, cur)
    assert_eq(parse_count, 1, "compute_context_from_parse must not reparse")
    assert_eq(b.type_fqn, a.type_fqn)
    assert_eq(b.in_local_or_anon, a.in_local_or_anon)
    assert_eq(b.type_ast and b.type_ast.name, a.type_ast and a.type_ast.name)
  end)
  parser.parse = original
  if not ok then
    error(err, 0)
  end
end)

test("copy.copy injects jdtls request and sets register/notification", function()
  local result_val, msg
  local client = { offset_encoding = "utf-16" }
  local function request(_client, params, cb)
    assert_true(type(params) == "string")
    cb(nil, "com.example.Outer.method.local")
  end
  copy.copy({
    client = client,
    request = request,
    params = "{}",
    source = copy_src,
    cursor = find_cursor(copy_src, "local = 0", 1),
    setreg = function(reg, value)
      assert_eq(reg, "+")
      result_val = value
    end,
    notify = function(m)
      msg = m
    end,
  })
  assert_eq(result_val, "com.example.Outer#method.local")
  assert_eq(msg, "Copied: com.example.Outer#method.local")
end)

test("copy.copy preserves error/no-result notifications and fallback format", function()
  local client = { offset_encoding = "utf-16" }
  local msgs = {}
  local setvals = {}
  local function notify(m)
    msgs[#msgs + 1] = m
  end
  local function setreg(_, v)
    setvals[#setvals + 1] = v
  end
  copy.copy({
    client = client,
    request = function(_, _, cb)
      cb(nil, "com.example.Outer.inherited")
    end,
    params = "{}",
    source = copy_src,
    cursor = find_cursor(copy_src, "local = 0", 1),
    setreg = setreg,
    notify = notify,
  })
  assert_eq(setvals[1], "com.example.Outer.inherited")

  copy.copy({
    client = client,
    request = function(_, _, cb)
      cb(nil, nil)
    end,
    params = "{}",
    source = copy_src,
    cursor = find_cursor(copy_src, "local = 0", 1),
    setreg = setreg,
    notify = notify,
  })
  assert_eq(msgs[#msgs], "[jdtls] No Java element under cursor")

  copy.copy({
    client = client,
    request = function(_, _, cb)
      cb({ message = "boom" }, nil)
    end,
    params = "{}",
    source = copy_src,
    cursor = find_cursor(copy_src, "local = 0", 1),
    setreg = setreg,
    notify = notify,
  })
  assert_match(msgs[#msgs], "Copy fully qualified name failed")

  copy.copy({
    client = false,
    source = copy_src,
    cursor = find_cursor(copy_src, "local = 0", 1),
    setreg = setreg,
    notify = notify,
  })
  assert_eq(msgs[#msgs], "[jdtls] Not attached to this buffer")
end)

test("jump validates bounds and sets cursor with codepoint conversion", function()
  local jpath = tmp .. "/Jump.java"
  write_file(jpath, "package p;\nclass Jump {\n    /*中文*/ int 变量 = 1;\n}\n")
  local lines = coordinates.split_lines(assert(io.open(jpath, "rb")):read("*a"))
  local line = lines[3]
  local col_cp = 20 -- start of 变量
  local cand = matcher.make_file_line_candidate(jpath, lines, 3, col_cp)
  assert_true(cand)
  assert_eq(actions.jump(cand), true)
  local pos = vim.api.nvim_win_get_cursor(0)
  assert_eq(pos[1], 3)
  assert_eq(pos[2], coordinates.cp_to_byte_col(line, col_cp))

  -- A lir-style deferred `normal! 0` queued before the jump must not leave the
  -- cursor at column 0 on the target line.
  local reset_ran = false
  vim.schedule(function()
    vim.cmd("normal! 0")
    reset_ran = true
  end)
  assert_eq(actions.jump(cand), true)
  vim.wait(1000, function()
    return reset_ran
  end, 10)
  local after_reset = vim.api.nvim_win_get_cursor(0)
  assert_eq(after_reset[1], 3)
  assert_eq(after_reset[2], coordinates.cp_to_byte_col(line, col_cp))

  -- Telescope mappings run while the prompt is in Insert mode; leaving it after
  -- the jump can shift the cursor one byte left on the target line. The
  -- deferred restore must cover a non-zero wrong column, not just column 0.
  local drift_ran = false
  vim.schedule(function()
    vim.cmd("normal! h")
    drift_ran = true
  end)
  assert_eq(actions.jump(cand), true)
  vim.wait(1000, function()
    return drift_ran
  end, 10)
  local after_drift = vim.api.nvim_win_get_cursor(0)
  assert_eq(after_drift[1], 3)
  assert_eq(after_drift[2], coordinates.cp_to_byte_col(line, col_cp))

  local bad_line = matcher.make_file_line_candidate(jpath, lines, 3, col_cp)
  bad_line.lnum = 99
  local ok, err = actions.jump(bad_line)
  assert_false(ok)
  assert_match(err, "line out of range")
  local bad_col = matcher.make_file_line_candidate(jpath, lines, 3, col_cp)
  bad_col.col_cp = 999
  local ok2, err2 = actions.jump(bad_col)
  assert_false(ok2)
  assert_match(err2, "column out of range")
end)

vim.fn.delete(tmp, "rf")
print(string.format("%d passed, %d failed", passed, failed))
if failed > 0 then
  os.exit(1)
end
