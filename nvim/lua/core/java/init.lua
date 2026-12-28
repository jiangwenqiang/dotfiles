-- Public facade for Java reference parsing, resolution, copy formatting and
-- Telescope integration. Internal responsibilities live under core.java.*.

local reference = require("core.java.reference")
local resolver = require("core.java.resolver")
local actions = require("core.java.actions")
local telescope = require("core.java.telescope")
local format = require("core.java.format")
local endpoint = require("core.java.endpoint")

local M = {}

M.trim = reference.trim
M.parse_input = reference.parse_input
M.is_reference = reference.is_reference
M.is_unambiguous_reference = reference.is_unambiguous_reference

M.resolve_async = resolver.resolve_async
M.resolve_sync = resolver.resolve_sync
M.cancel = resolver.cancel

M.jump = actions.jump
M.pick = actions.pick

M.on_prompt_submit = telescope.on_prompt_submit
M.attach_mappings = telescope.attach_mappings

M.open_endpoints = endpoint.open
M.find_endpoints_async = endpoint.find_async

M.compute_context = format.compute_context
M.format_reference = format.format_reference

return M
