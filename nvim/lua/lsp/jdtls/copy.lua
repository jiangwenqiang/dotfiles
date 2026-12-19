-- JDTLS copy helpers
-- Asks jdtls for names of the element under the cursor and puts them on the
-- system clipboard.

local M = {}

--- Register copy mappings for a buffer with jdtls attached.
--- @param bufnr integer
function M.setup(bufnr)
    vim.keymap.set("n", "<leader>ly", M.fqn, {
        buffer = bufnr,
        desc = "Copy Fully Qualified Name",
    })
end

--- Copy the fully qualified name of the element under the cursor.
function M.fqn()
    local client = vim.lsp.get_clients({ bufnr = 0, name = "jdtls" })[1]
    if not client then
        vim.notify("[jdtls] Not attached to this buffer", vim.log.levels.WARN)
        return
    end

    -- jdtls decodes this argument with JSONUtility.toModel, which only handles
    -- a JSON string (or JsonElement), not a plain object map. Passing a table
    -- makes the command return null silently.
    local params = vim.json.encode(vim.lsp.util.make_position_params(0, client.offset_encoding))
    client:request("workspace/executeCommand", {
        command = "java.getFullyQualifiedName",
        arguments = { params },
    }, function(err, result)
        if result then
            vim.fn.setreg("+", result)
            vim.notify("Copied: " .. result, vim.log.levels.INFO)
        elseif err then
            vim.notify("[jdtls] Copy fully qualified name failed: " .. vim.inspect(err), vim.log.levels.ERROR)
        else
            vim.notify("[jdtls] No Java element under cursor", vim.log.levels.WARN)
        end
    end, 0)
end

return M
