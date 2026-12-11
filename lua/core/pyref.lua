-- hover.nvim provider: the docs.python.org entry (description, parameters, examples) for
-- the Python symbol under the cursor, from the offline devdocs set (editor/devdocs.lua).
-- pyright's hover only has the stub signature for most of the standard library.
--
-- Unlike cppreference, a Python page documents a whole module, and pandoc drops the
-- per-symbol anchors. So this reads devdocs' raw download (docs/<slug>.json, one page
-- of HTML per line), where every entry is a <dl> whose <dt id="os.path.join"> names
-- it, and converts just that <dl> with the same converter the extracted pages use.
--
-- The id comes from pyright's definition: the module from the file path (stdlib or
-- typeshed stubs only) plus the classes enclosing the definition line.

-- matches the system python3; another version is one devdocs download away
local slug = 'python~3.12'
local data = vim.fn.stdpath 'data' .. '/devdocs/'

-- implementation modules documented under another name
local aliases = { posixpath = 'os.path', ntpath = 'os.path', genericpath = 'os.path', _collections_abc = 'collections.abc' }

local function downloaded()
  local ok, state = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(data .. 'state.json'), ''))
  end)
  return ok and type(state[slug]) == 'table' and state[slug].downloaded == true and vim.uv.fs_stat(data .. 'docs/' .. slug .. '.json') ~= nil
end

local requested = false

-- not in devdocs' ensure_installed (cpp, c), so it is installed explicitly
local function install()
  if requested then
    return vim.notify(('Python docs: "%s" still downloading, try again when devdocs reports it done'):format(slug))
  end
  requested = true
  vim.notify(('Python docs: downloading "%s" (~20 MB); try again in a few seconds'):format(slug))
  require('lazy').load { plugins = { 'devdocs.nvim' } }
  require('devdocs.docs').InstallDocs(slug)
end

--- @type { ids: table<string, integer>, pages: table<string, integer>, tail: table<string, string[]> }?
local index

-- one pass over the raw lines, without decoding them: in the JSON the HTML quotes are \"
local function build()
  local ids, pages, tail = {}, {}, {}
  local f = assert(io.open(data .. 'docs/' .. slug .. '.json'))
  local offset = 0
  for line in f:lines() do
    local key = line:match '^{"key":"([^"]+)"'
    if key then
      pages[key] = offset
      for id in line:gmatch '<dt class=\\"sig sig%-object py\\" id=\\"([^\\"]+)\\"' do
        ids[id] = offset
        local t = id:match '([^.]+)$'
        tail[t] = tail[t] or {}
        table.insert(tail[t], id)
      end
    end
    offset = offset + #line + 1
  end
  f:close()
  return { ids = ids, pages = pages, tail = tail }
end

local function page_html(offset)
  local f = assert(io.open(data .. 'docs/' .. slug .. '.json'))
  f:seek('set', offset)
  local entry = vim.json.decode(f:read '*l')
  f:close()
  return entry.key, entry.value
end

-- the <dl> holding <dt id="id">, nested entries (a class's methods) included
local function entry_html(html, id)
  local dt = html:find('id="' .. id .. '"', 1, true)
  local start, pos = nil, 1
  while true do
    local s = html:find('<dl[ >]', pos)
    if not s or s > dt then
      break
    end
    start, pos = s, s + 1
  end
  local depth, i = 0, start
  while true do
    local open, close = html:find('<dl[ >]', i), html:find('</dl>', i, true)
    if not close then
      return html:sub(start)
    elseif open and open < close then
      depth, i = depth + 1, open + 1
    else
      depth, i = depth - 1, close + 5
      if depth == 0 then
        return html:sub(start, close + 4)
      end
    end
  end
end

-- module and enclosing classes of the definition, or nil outside the standard library
local function definition_scope(uri, line)
  local path = vim.uri_to_fname(uri)
  if path:find('/site-packages/', 1, true) or path:find('/dist-packages/', 1, true) then
    return nil
  end
  local rel = path:match '/typeshed%-fallback/stdlib/(.+)%.pyi?$' or path:match '/python3%.%d+/(.+)%.pyi?$'
  if not rel then
    return nil
  end
  local mod = rel:gsub('/__init__$', ''):gsub('/', '.')
  mod = aliases[mod] or mod

  local lines = vim.fn.readfile(path, '', line + 1)
  local indent = #(lines[line + 1] or ''):match '^%s*'
  local classes = {}
  for l = line, 1, -1 do
    local text = lines[l]
    local ind = #text:match '^%s*'
    if ind < indent and text:match '%S' then
      indent = ind
      local cls = text:match '^%s*class%s+([%w_]+)'
      if cls then
        table.insert(classes, 1, cls)
      end
      if ind == 0 then
        break
      end
    end
  end
  return { module = mod, classes = classes }
end

local function definition(bufnr, pos, cb)
  local client = vim.lsp.get_clients({ bufnr = bufnr, name = 'pyright' })[1]
  if not client then
    return cb(nil, 'pyright is not attached')
  end
  local params = {
    textDocument = { uri = vim.uri_from_bufnr(bufnr) },
    position = { line = pos[1] - 1, character = vim.lsp.util.character_offset(bufnr, pos[1] - 1, pos[2], client.offset_encoding) },
  }
  client:request('textDocument/definition', params, function(_, res)
    local loc = res and (res[1] or res)
    local uri = loc and (loc.targetUri or loc.uri)
    local range = loc and (loc.targetSelectionRange or loc.range)
    cb(uri and range and { uri = uri, line = range.start.line } or nil)
  end, bufnr)
end

-- ids for `word` in that scope: the exact dotted name, else same name in the same package
local function candidates(word, scope)
  local ids = index.ids
  local cls = table.concat(scope.classes, '.')
  local full = cls ~= '' and cls .. '.' .. word or word
  local exact = { full, scope.module .. '.' .. full }
  for _, id in ipairs(exact) do
    if ids[id] then
      return { id }
    end
  end
  if word == scope.module:match '([^.]+)$' and index.pages['library/' .. scope.module] then
    return { 'module:' .. scope.module }
  end
  local all = index.tail[word] or {}
  local inner, pkg = scope.classes[#scope.classes], scope.module:match '^[^.]+'
  local hits = vim.tbl_filter(function(id)
    if inner then
      return id:match '([^.]+)%.[^.]+$' == inner
    end
    return id:match '^[^.]+' == pkg
  end, all)
  return #hits > 0 and hits or all
end

local function render(id, done)
  local html, key
  if id:sub(1, 7) == 'module:' then
    key, html = page_html(index.pages['library/' .. id:sub(8)])
    -- the module's introduction: everything before its first entry
    html = html:sub(1, (html:find('<dl class="py ', 1, true) or #html + 1) - 1)
  else
    key, html = page_html(index.ids[id])
    html = entry_html(html, id)
  end
  local out = vim.fn.tempname() .. '.md'
  require('lazy').load { plugins = { 'devdocs.nvim' } }
  require('devdocs.docs').ConvertHtmlToMarkdown(html, out, function()
    vim.schedule(function()
      local ok, lines = pcall(vim.fn.readfile, out)
      vim.fn.delete(out)
      if not ok then
        return done(false)
      end
      -- links reduced to their label: the targets are relative devdocs paths
      local text = table.concat(lines, '\n'):gsub('%[([^%[%]]-)%]%b()', '%1')
      local header = { '# ' .. id:gsub('^module:', ''), '', '*' .. key .. '*', '' }
      done { lines = vim.list_extend(header, vim.split(text, '\n')), filetype = 'markdown' }
    end)
  end)
end

--- @type Hover.Provider
local provider = {
  name = 'Python docs',
  priority = 100,
  enabled = function(bufnr)
    return vim.bo[bufnr].filetype == 'python'
  end,
  execute = function(params, done)
    if not downloaded() then
      install()
      return done(false)
    end
    requested = false
    index = index or build()
    local word = vim.fn.expand '<cword>'
    definition(params.bufnr, params.pos, function(def, err)
      vim.schedule(function()
        local scope = def and definition_scope(def.uri, def.line)
        if not scope then
          vim.notify(('Python docs: "%s" is %s'):format(word, err or 'not a standard-library symbol'), vim.log.levels.INFO)
          return done(false)
        end
        local list = candidates(word, scope)
        if #list == 0 then
          vim.notify(('Python docs: no entry for "%s"'):format(word), vim.log.levels.INFO)
          return done(false)
        elseif #list == 1 then
          return render(list[1], done)
        end
        vim.ui.select(list, { prompt = 'Python docs' }, function(id)
          if not id then
            return done(false)
          end
          render(id, done)
        end)
      end)
    end)
  end,
}

return provider
