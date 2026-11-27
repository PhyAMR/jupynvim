-- LSP notebook protocol (notebookDocument/*) implementation.
--
-- For LSP servers that advertise `notebookDocumentSync` (Astral's `ty`,
-- and any future notebook-aware server), we send notebookDocument/didOpen,
-- didChange, and didClose. The server receives proper cell structure
-- instead of choking on our rendered-cell textDocument view.
--
-- Why this layer exists:
--   ty (and similar) hooks the `.ipynb` extension. When Neovim auto-sends
--   `textDocument/didOpen` for an `.ipynb` URI, ty registers the buffer
--   as a Text document, then any salsa query that resolves it tries
--   `Notebook::from_source_code(buffer_text)` because is_notebook returns
--   true for the .ipynb extension. That parses the buffer as JSON and
--   fails, emitting "Failed to read notebook ... isn't valid JSON".
--
-- Two design decisions follow from ty's source (see ty_server/src/system.rs
-- and the e2e tests in ty_server/tests/e2e/notebook.rs):
--
--   1. NOT use `file://` for the notebook URI. ty's DocumentKey::from_url
--      routes file:// to a path that any unrelated salsa query can resolve
--      back to disk; if the disk read fails, the same error surfaces
--      independently of our didOpen. Use `jupynvim:/` (virtual) so ty's
--      Opaque path is taken; no disk fallback.
--
--   2. Detach the auto-attached LSP client from the buffer at the Neovim
--      level (vim.lsp.buf_detach_client). This suppresses the auto
--      textDocument/{didOpen,didChange,didClose} cascade that triggers
--      ty's text-Document-with-.ipynb-extension trap. We still hold the
--      client object to send notebookDocument/* messages directly via
--      client:notify(); diagnostics come back via the standard
--      publishDiagnostics handler which we override per-buffer to map
--      cell URIs back to buffer lines.
--
-- Cell URI scheme follows VSCode convention: vscode-notebook-cell:/<path>#<id>.
-- Cell ids in nbformat are stable across opens, so URIs survive reopens.

local M = {}

-- Per-buffer state.
-- {
--   notebook_uri = "jupynvim:/path/to/notebook.ipynb",
--   notebook_version = N,
--   notebook_cells = { { kind, document } },             -- LSP NotebookCell[]
--   cell_text_documents = { { uri, languageId, version, text } },
--   cell_uri_to_id = { [cell_uri] = cell_id },           -- for diagnostic mapping
--   client_ids = { ... },                                -- clients we registered with
--   client_uris = { [client_id] = notebook URI },        -- see notebook_uri_for_client
-- }
local state = {}

local function notebook_uri_for(path)
  if not path or path == "" then return nil end
  -- Strip drive letter on windows? Path is absolute; just prefix the scheme.
  return "jupynvim:" .. path
end

-- The notebook URI a given client is told about. basedpyright/pyright pin
-- `scheme = "file"` in their notebookSelector and look cells up under
-- Uri.file(<cell path>): with the jupynvim: URI the cells still open, but
-- every request and diagnostic addressed to a cell URI misses them. Servers
-- that don't pin a scheme (ty, ruff) keep the virtual URI, for the reason in
-- the header. Cell URIs are the same either way (cell_uri drops the scheme).
local function notebook_uri_for_client(path, client)
  local sync = client.server_capabilities.notebookDocumentSync
  for _, sel in ipairs(type(sync) == "table" and sync.notebookSelector or {}) do
    if type(sel.notebook) == "table" and sel.notebook.scheme == "file" then
      return vim.uri_from_fname(path)
    end
  end
  return notebook_uri_for(path)
end

local function cell_uri(notebook_uri, cell_id)
  -- vscode-notebook-cell scheme matches what ty's tests assume; the path
  -- portion mirrors the notebook path (decorative; ty just uses it as a
  -- unique key) and the fragment carries the cell id for stable identity.
  local path = notebook_uri:gsub("^[^:]+:", "")
  return "vscode-notebook-cell:" .. path .. "#" .. cell_id
end

local function cell_kind(cell)
  -- LSP NotebookCellKind: 1 = Markup, 2 = Code.
  if cell.cell_type == "code" then return 2 end
  return 1
end

local function cell_language(cell, default_lang)
  if cell.cell_type == "markdown" then return "markdown" end
  if cell.cell_type == "raw" then return "plaintext" end
  return default_lang or "python"
end

local function cells_to_protocol(notebook_uri, cells, default_lang)
  local notebook_cells = {}
  local cell_text_documents = {}
  local uri_to_id = {}
  for _, c in ipairs(cells) do
    local uri = cell_uri(notebook_uri, c.id)
    uri_to_id[uri] = c.id
    table.insert(notebook_cells, { kind = cell_kind(c), document = uri })
    table.insert(cell_text_documents, {
      uri = uri,
      languageId = cell_language(c, default_lang),
      version = 1,
      text = c.source or "",
    })
  end
  return notebook_cells, cell_text_documents, uri_to_id
end

local function supports_notebook(client)
  return client and client.server_capabilities
    and client.server_capabilities.notebookDocumentSync ~= nil
end

-- Map a cell URI + cell-relative line back to a buffer line (1-based).
-- Used by publishDiagnostics override so ty's per-cell diagnostics land
-- on the right buffer rows.
local function buf_line_for_cell(buf, target_cell_uri, cell_line)
  local s = state[buf]
  if not s then return nil end
  local cell_id = s.cell_uri_to_id[target_cell_uri]
  if not cell_id then return nil end
  local Notebook = require("jupynvim.notebook")
  local nb = Notebook.get(buf)
  if not nb then return nil end
  local _, ranges = nb:to_lines()
  for _, r in ipairs(ranges) do
    if r.id == cell_id then
      return r.start + cell_line + 1
    end
  end
  return nil
end

-- ---------- request translation ----------
--
-- Neovim addresses requests to the notebook buffer's file:// URI, which a
-- notebook-aware server never opened (it only knows the cell URIs). Position
-- requests that make sense within one cell are re-addressed to the code cell
-- under the cursor, and line numbers in the reply are shifted back to buffer
-- rows. Columns need no mapping: cell lines sit verbatim in the buffer.
-- Diagnostic pulls are fanned out over the cells (pull_cells). Everything
-- else (formatting, semantic tokens, code actions, rename, ...) still gets
-- an empty reply.
local TRANSLATED = {
  ["textDocument/hover"] = true,
  ["textDocument/signatureHelp"] = true,
  ["textDocument/completion"] = true,
  ["textDocument/definition"] = true,
  ["textDocument/declaration"] = true,
  ["textDocument/typeDefinition"] = true,
  ["textDocument/implementation"] = true,
  ["textDocument/references"] = true,
  ["textDocument/documentHighlight"] = true,
}

local function buf_for_uri(uri)
  for b, _ in pairs(state) do
    if vim.api.nvim_buf_is_valid(b) and vim.uri_from_bufnr(b) == uri then return b end
  end
end

-- Push edits not yet sent to the server. Completion fires from TextChangedI
-- handlers that can run before ours, so the server could miss the last
-- keystroke; on_text_change is a no-op when nothing changed.
local function flush(buf)
  local nb = require("jupynvim.notebook").get(buf)
  if not nb then return end
  nb:sync_from_buffer()
  M.on_text_change(buf, nb)
  return nb
end

-- Cell URI and first buffer row (0-based) of the code cell holding `row`.
local function code_cell_at(buf, nb, row)
  local s = state[buf]
  local _, ranges = nb:to_lines()
  for _, r in ipairs(ranges) do
    if row >= r.start and row < r.stop then
      if r.type ~= "code" then return end
      return cell_uri(s.notebook_uri, r.id), r.start
    end
  end
end

-- Shift a Range, or an { insert, replace } pair of them, by `delta` lines.
local function shift(range, delta)
  if type(range) ~= "table" then return end
  if range.insert then
    shift(range.insert, delta)
    shift(range.replace, delta)
  elseif range.start then
    range.start.line = range.start.line + delta
    range["end"].line = range["end"].line + delta
  end
end

-- TextEdit has .range, InsertReplaceEdit has .insert/.replace; shift() takes both.
local function shift_item(item, delta)
  if item.textEdit then shift(item.textEdit.range or item.textEdit, delta) end
  for _, e in ipairs(item.additionalTextEdits or {}) do shift(e.range, delta) end
end

local function shift_completion(result, delta)
  if type(result) ~= "table" then return end
  for _, item in ipairs(result.items or result) do shift_item(item, delta) end
  if result.itemDefaults then shift(result.itemDefaults.editRange, delta) end
end

-- Location / LocationLink: one pointing at a cell moves to the notebook
-- buffer (rows offset by that cell's start); real files are left alone.
local function map_location(buf, loc, delta)
  local key = loc.targetUri and "targetUri" or "uri"
  shift(loc.originSelectionRange, delta)
  local first = state[buf].cell_uri_to_id[loc[key]] and buf_line_for_cell(buf, loc[key], 0)
  if not first then return end
  loc[key] = vim.uri_from_bufnr(buf)
  shift(loc.range, first - 1)
  shift(loc.targetRange, first - 1)
  shift(loc.targetSelectionRange, first - 1)
end

local function map_result(buf, method, result, delta)
  if type(result) ~= "table" then return result end
  if method == "textDocument/hover" then
    shift(result.range, delta)
  elseif method == "textDocument/completion" then
    shift_completion(result, delta)
  elseif method == "textDocument/documentHighlight" then
    for _, h in ipairs(result) do shift(h.range, delta) end
  elseif method ~= "textDocument/signatureHelp" then -- go-to-* and references
    if result.uri or result.targetUri then
      map_location(buf, result, delta)
    else
      for _, loc in ipairs(result) do map_location(buf, loc, delta) end
    end
  end
  return result
end

-- Re-address `params` (aimed at the notebook buffer `buf`) to the cell under
-- its position. Returns the cell's params and its buffer row offset, or nil
-- when the position isn't in a code cell.
local function to_cell(buf, params)
  if not params.position then return end
  local nb = flush(buf)
  if not nb then return end
  local uri, first = code_cell_at(buf, nb, params.position.line)
  if not uri then return end
  local p = vim.deepcopy(params)
  p.textDocument.uri = uri
  p.position.line = params.position.line - first
  return p, first
end

local function resolve_handler(self, method, handler)
  return handler or (self.handlers and self.handlers[method]) or vim.lsp.handlers[method]
end

-- Wrap `handler` (or the client's default for `method`) so the reply goes
-- through `map` and its context shows the request as the caller made it.
-- (completionItem/resolve needs nothing: the server echoes back the item it
-- is sent, whose edits we already shifted to buffer rows.)
local function wrap_handler(self, method, handler, bufnr, params, map)
  handler = resolve_handler(self, method, handler)
  if not handler then return nil end
  return function(err, result, ctx, config)
    ctx = vim.tbl_extend("force", ctx or {}, { bufnr = bufnr, params = params })
    return handler(err, map(result), ctx, config)
  end
end

-- Diagnostics. The pyright family (the servers given the file:// notebook
-- URI) registers textDocument/diagnostic and then reports only when pulled,
-- so Neovim's pull for the notebook buffer is answered by pulling every code
-- cell and merging the reports in buffer rows. ty and ruff push per cell
-- through the publishDiagnostics handler instead (and ty panics on a pull for
-- a cell URI, see on_attach), so their pulls keep the empty reply.
local function pulls_cells(buf, client_id)
  local uri = state[buf].client_uris and state[buf].client_uris[client_id]
  return uri ~= nil and uri:sub(1, 5) == "file:"
end

local function pull_cells(self, request, buf, params, handler, bufnr)
  local method = "textDocument/diagnostic"
  handler = resolve_handler(self, method, handler)
  local nb = flush(buf)
  if not (handler and nb) then return true, 0 end
  local s = state[buf]
  local _, ranges = nb:to_lines()
  local cells = vim.tbl_filter(function(r) return r.type == "code" end, ranges)
  local items, pending = {}, #cells
  local function finish()
    handler(nil, { kind = "full", items = items },
      { client_id = self.id, method = method, bufnr = buf, params = params }, nil)
  end
  if pending == 0 then
    vim.schedule(finish)
    return true, 0
  end
  for _, r in ipairs(cells) do
    request(self, method, { textDocument = { uri = cell_uri(s.notebook_uri, r.id) }, identifier = params.identifier },
      function(_, result)
        for _, d in ipairs(result and result.items or {}) do
          shift(d.range, r.start)
          items[#items + 1] = d
        end
        pending = pending - 1
        if pending == 0 then finish() end
      end, bufnr)
  end
  return true, 0
end

-- Wrap a client's notify so textDocument/* notifications targeting any of
-- the listed buffer URIs are silently dropped. The client keeps receiving
-- notebookDocument/* messages we send via the same notify, which sidesteps
-- ty's "auto-textDocument-with-.ipynb-extension trap" without detaching
-- the buffer. Detaching would leave Neovim's change tracking with stale
-- state for the (buf, client) pair, causing nil errors on later edits.
local _wrapped_notify = {}
local function install_notify_wrapper(client_id, suppressed_uri)
  if _wrapped_notify[client_id] then
    table.insert(_wrapped_notify[client_id], suppressed_uri)
    return
  end
  local client = vim.lsp.get_client_by_id(client_id)
  if not client then return end
  local suppressed = { suppressed_uri }
  _wrapped_notify[client_id] = suppressed
  local original_notify = client.notify
  client.notify = function(self, method, params)
    if type(method) == "string" and method:sub(1, 13) == "textDocument/" then
      local uri = params and params.textDocument and params.textDocument.uri
      if uri then
        for _, s in ipairs(suppressed) do
          if uri == s then return true end
        end
      end
    end
    return original_notify(self, method, params)
  end
  -- Wrap request the same way. Cursor moves and many other events trigger
  -- textDocument/* requests (hover, documentHighlight, codeAction, etc.).
  -- Letting these reach the server with an unknown URI gives -32602
  -- "Document is not open in the session" on every move. The ones in
  -- TRANSLATED, and pyright-family diagnostic pulls, are re-addressed to the
  -- cells instead (see above).
  local original_request = client.request
  client.request = function(self, method, params, handler, bufnr)
    if type(method) == "string" and method:sub(1, 13) == "textDocument/" then
      local uri = params and params.textDocument and params.textDocument.uri
      if uri and vim.tbl_contains(suppressed, uri) then
        -- Find the buffer for this URI so handlers that assert on
        -- ctx.bufnr (e.g. vim/lsp/semantic_tokens.lua) don't crash.
        local target_buf = buf_for_uri(uri)
        if target_buf and method == "textDocument/diagnostic" and pulls_cells(target_buf, self.id) then
          return pull_cells(self, original_request, target_buf, params, handler, bufnr)
        end
        local cell_params, delta
        if target_buf and TRANSLATED[method] then cell_params, delta = to_cell(target_buf, params) end
        if cell_params then
          return original_request(self, method, cell_params, wrap_handler(self, method, handler, target_buf, params, function(r)
            return map_result(target_buf, method, r, delta)
          end), bufnr)
        end
        if handler then
          vim.schedule(function()
            handler(nil, nil, {
              client_id = self.id,
              method = method,
              bufnr = target_buf or vim.api.nvim_get_current_buf(),
              params = params,
            }, nil)
          end)
        end
        return true, 0
      end
    end
    return original_request(self, method, params, handler, bufnr)
  end
end

-- Override publishDiagnostics for a client so cell-URI diagnostics map
-- to buffer lines. Keep one wrapped version per client so we don't
-- double-wrap on multiple LspAttach events.
local _wrapped_handlers = {}
local function install_diagnostic_handler(client_id)
  if _wrapped_handlers[client_id] then return end
  _wrapped_handlers[client_id] = true
  local client = vim.lsp.get_client_by_id(client_id)
  if not client then return end
  local original = client.handlers and client.handlers["textDocument/publishDiagnostics"]
                  or vim.lsp.handlers["textDocument/publishDiagnostics"]
  client.handlers = client.handlers or {}
  -- Accumulator of mapped diagnostics per (buf, client_id, cell_uri) so each
  -- cell's publish doesn't overwrite the previous one when we re-issue
  -- against the buffer URI. Without this, the last cell publish (often n=0)
  -- wipes diagnostics from earlier cells.
  -- Layout: _accum[buf][client_id][cell_uri] = { diag, diag, ... }
  client.handlers["textDocument/publishDiagnostics"] = function(err, result, ctx, config)
    if not result or not result.uri then
      return original and original(err, result, ctx, config)
    end
    -- Find which buffer holds a notebook with this cell URI.
    local target_buf, target_state
    for buf, s in pairs(state) do
      if s.cell_uri_to_id[result.uri] then
        target_buf = buf
        target_state = s
        break
      end
    end
    if not target_buf then
      -- Not one of our cell URIs; pass through unchanged.
      return original and original(err, result, ctx, config)
    end
    -- Re-write each diagnostic's range to the buffer's line numbering.
    local mapped = {}
    for _, d in ipairs(result.diagnostics or {}) do
      local start_line = buf_line_for_cell(target_buf, result.uri, d.range.start.line)
      local end_line = buf_line_for_cell(target_buf, result.uri, d.range["end"].line)
      if start_line and end_line then
        local copy = vim.deepcopy(d)
        copy.range.start.line = start_line - 1
        copy.range["end"].line = end_line - 1
        table.insert(mapped, copy)
      end
    end
    -- Update the accumulator for this cell and re-issue the FULL list
    -- across all cells so we don't overwrite previous publishes.
    target_state.diag_accum = target_state.diag_accum or {}
    target_state.diag_accum[ctx.client_id] = target_state.diag_accum[ctx.client_id] or {}
    target_state.diag_accum[ctx.client_id][result.uri] = mapped
    local merged = {}
    for _, cell_diags in pairs(target_state.diag_accum[ctx.client_id]) do
      for _, d in ipairs(cell_diags) do table.insert(merged, d) end
    end
    local rewritten = {
      uri = vim.uri_from_bufnr(target_buf),
      diagnostics = merged,
      version = result.version,
    }
    return original and original(err, rewritten, ctx, config)
  end
end

-- Public: called from init.lua's LspAttach autocmd. If `client` advertises
-- notebookDocumentSync, detach from the buffer (suppressing the auto
-- textDocument cascade) and send notebookDocument/didOpen.
function M.on_attach(buf, nb, client)
  if not supports_notebook(client) then return end
  if not vim.api.nvim_buf_is_valid(buf) then return end
  local nb_path = nb and nb.path
  if not nb_path then return end

  local notebook_uri = notebook_uri_for(nb_path)
  local default_lang = nb and nb.notebook_meta
    and nb.notebook_meta.language or "python"

  local s = state[buf]
  if not s then
    local notebook_cells, cell_text_documents, uri_to_id = cells_to_protocol(
      notebook_uri, nb.cells, default_lang)
    s = {
      notebook_uri = notebook_uri,
      notebook_version = 1,
      notebook_cells = notebook_cells,
      cell_text_documents = cell_text_documents,
      cell_uri_to_id = uri_to_id,
      client_ids = {},
      client_uris = {},
    }
    state[buf] = s
  end

  -- Only send didOpen + register the diagnostic handler once per (buf, client).
  for _, cid in ipairs(s.client_ids) do
    if cid == client.id then
      -- Re-attach without re-init: just make sure the suppression is still
      -- in place (idempotent install).
      install_notify_wrapper(client.id, vim.uri_from_bufnr(buf))
      return
    end
  end
  table.insert(s.client_ids, client.id)
  s.client_uris[client.id] = notebook_uri_for_client(nb_path, client)

  install_diagnostic_handler(client.id)

  -- Send textDocument/didClose now (before wrapping notify) so the server
  -- forgets the textDocument view it briefly held during the auto-attach.
  -- This retracts the failed-JSON-parse diagnostic.
  local file_uri = vim.uri_from_bufnr(buf)
  pcall(function()
    client:notify("textDocument/didClose", {
      textDocument = { uri = file_uri },
    })
  end)

  -- Now wrap notify to silently drop future textDocument/* messages
  -- targeting this URI. Without this, Neovim's change tracker auto-sends
  -- textDocument/didChange on every edit, which the server rejects with
  -- -32602 because the textDocument is closed. notebookDocument/* messages
  -- still flow through; the server stays "attached" at the Neovim level
  -- which keeps change-tracking state intact (avoids buf_detach nil errors).
  install_notify_wrapper(client.id, file_uri)

  client:notify("notebookDocument/didOpen", {
    notebookDocument = {
      uri = s.client_uris[client.id],
      notebookType = "jupyter-notebook",
      version = s.notebook_version,
      cells = s.notebook_cells,
    },
    cellTextDocuments = s.cell_text_documents,
  })
  -- NOTE: ty uses push diagnostics (publishDiagnostics) for notebooks/cells
  -- per its source comment in crates/ty_server/src/server/api/diagnostics.rs.
  -- Sending textDocument/diagnostic for a cell URI panics ty's handler
  -- (LspDiagnostics::NotebookDocument hits expect_text_document → panic!).
  -- So we don't pull for cells from ty: its (and ruff's) push path comes
  -- through our overridden publishDiagnostics handler. basedpyright only
  -- answers pulls, so for the pyright family the notebook pull is fanned
  -- out over the cells (pull_cells).
end

-- Public: called from init.lua's TextChanged autocmd. Diffs cells against
-- last-known state and sends notebookDocument/didChange to registered
-- clients. Per-cell full sync (changes = { text = full_cell_text }).
function M.on_text_change(buf, nb)
  local s = state[buf]
  if not s or #s.client_ids == 0 then return end

  local notebook_uri = s.notebook_uri
  local default_lang = nb and nb.notebook_meta
    and nb.notebook_meta.language or "python"
  local new_notebook_cells, new_cell_text_documents, new_uri_to_id = cells_to_protocol(
    notebook_uri, nb.cells, default_lang)

  -- Index old/new by URI for diff computation.
  local old_by_uri = {}
  for i, c in ipairs(s.cell_text_documents) do
    old_by_uri[c.uri] = { idx = i, text = c.text, version = c.version }
  end
  local new_by_uri = {}
  for i, c in ipairs(new_cell_text_documents) do
    new_by_uri[c.uri] = { idx = i, text = c.text, languageId = c.languageId }
  end

  -- Structural changes: which cell URIs were added or removed.
  local added = {}
  local removed = {}
  for uri, _ in pairs(new_by_uri) do
    if not old_by_uri[uri] then table.insert(added, uri) end
  end
  for uri, _ in pairs(old_by_uri) do
    if not new_by_uri[uri] then table.insert(removed, uri) end
  end

  -- Content changes: same URI, different text. Bump per-cell version.
  local content_changes = {}
  for uri, new_c in pairs(new_by_uri) do
    local old_c = old_by_uri[uri]
    if old_c and old_c.text ~= new_c.text then
      local new_version = (old_c.version or 1) + 1
      new_cell_text_documents[new_c.idx].version = new_version
      table.insert(content_changes, {
        document = { uri = uri, version = new_version },
        changes = { { text = new_c.text } },
      })
    elseif old_c then
      new_cell_text_documents[new_c.idx].version = old_c.version or 1
    end
  end

  local structural = #added > 0 or #removed > 0
  if #content_changes == 0 and not structural then return end

  s.notebook_version = s.notebook_version + 1

  local change_event = {}
  if structural then
    -- Send a single ArrayChange that replaces the whole cell list. Simpler
    -- than tracking individual moves; ty handles this.
    local opened_docs = {}
    for _, uri in ipairs(added) do
      local idx = new_by_uri[uri].idx
      table.insert(opened_docs, new_cell_text_documents[idx])
    end
    local closed_docs = {}
    for _, uri in ipairs(removed) do
      table.insert(closed_docs, { uri = uri })
    end
    change_event.cells = {
      structure = {
        array = {
          start = 0,
          deleteCount = #s.notebook_cells,
          cells = new_notebook_cells,
        },
        didOpen = opened_docs,
        didClose = closed_docs,
      },
    }
  end
  if #content_changes > 0 then
    change_event.cells = change_event.cells or {}
    change_event.cells.textContent = content_changes
  end

  for _, cid in ipairs(s.client_ids) do
    local client = vim.lsp.get_client_by_id(cid)
    if client then
      client:notify("notebookDocument/didChange", {
        notebookDocument = { uri = s.client_uris[cid] or s.notebook_uri, version = s.notebook_version },
        change = change_event,
      })
    end
  end

  s.notebook_cells = new_notebook_cells
  s.cell_text_documents = new_cell_text_documents
  s.cell_uri_to_id = new_uri_to_id
end

-- Public: called from init.lua's BufWipeout. Sends notebookDocument/didClose
-- and clears state.
function M.on_close(buf)
  local s = state[buf]
  if not s then return end
  local cell_doc_ids = {}
  for _, c in ipairs(s.cell_text_documents) do
    table.insert(cell_doc_ids, { uri = c.uri })
  end
  for _, cid in ipairs(s.client_ids) do
    local client = vim.lsp.get_client_by_id(cid)
    if client then
      client:notify("notebookDocument/didClose", {
        notebookDocument = { uri = s.client_uris[cid] or s.notebook_uri },
        cellTextDocuments = cell_doc_ids,
      })
    end
  end
  state[buf] = nil
end

-- Public: get the cell URI for a given buffer line (1-based). Used by
-- request-translation paths (hover, completion) to redirect to the cell.
function M.cell_pos_for_buf_line(buf, nb, lnum, col)
  local s = state[buf]
  if not s then return nil end
  local _, ranges = nb:to_lines()
  for _, r in ipairs(ranges) do
    if (lnum - 1) >= r.start and (lnum - 1) < r.stop then
      local cell_line = (lnum - 1) - r.start
      return cell_uri(s.notebook_uri, r.id), cell_line, col
    end
  end
  return nil
end

return M
