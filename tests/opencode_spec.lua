local function assert_eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(string.format("%s: expected %s, got %s", msg or "assert_eq", vim.inspect(expected), vim.inspect(actual)))
  end
end

-- Stub termopen so unit tests do not spawn a live TUI process
local spawned_terms = {}
vim.fn.termopen = function(cmd, opts)
  table.insert(spawned_terms, { cmd = cmd, opts = opts })
  return 4242
end

local spec = require("plugins.opencode")
assert(type(spec) == "table" and spec.name == "opencode-bridge", "expected lazy.nvim plugin spec")
spec.config()

local bridge = package.loaded["opencode_bridge"]
assert(type(bridge) == "table", "expected opencode_bridge module in package.loaded")
assert_eq(bridge._encode_rpc_body({}), '{"input":{}}', "empty input must encode as JSON object, not array")
assert_eq(bridge._encode_rpc_body(nil), '{"input":{}}', "nil input must encode as JSON object")

-- Verify _rpc_call passes -H x-opencode-directory:<cwd> (not --param location=...)
local captured_argv = nil
local orig_system = vim.system
vim.system = function(argv, opts, cb)
  captured_argv = argv
  return { kill = function() end }
end
bridge._rpc_call("get", {})
vim.system = orig_system
assert(captured_argv ~= nil, "vim.system should have been called")
assert_eq(captured_argv[5], "-H", "expected -H header flag for directory scoping")
assert(
  vim.startswith(captured_argv[6], "x-opencode-directory:"),
  "expected x-opencode-directory header, got " .. tostring(captured_argv[6])
)

-- Stub _rpc_call for deterministic unit testing
local rpc_calls = {}
local next_submit_response = { text = "", seq = 4, timedOut = false }
bridge._rpc_call = function(method, input, on_done)
  table.insert(rpc_calls, { method = method, input = input })
  if method == "get" then
    if on_done then
      on_done({ text = "", seq = 1 })
    end
  elseif method == "submit" then
    if on_done then
      on_done(next_submit_response)
    end
  elseif method == "wait" then
    -- Do not auto-loop in unit test
  end
end

-- 1. open_prompt opens markdown acwrite buffer in the current window (no split) and spawns hidden TUI terminal
local initial_win = vim.api.nvim_get_current_win()
local initial_win_count = #vim.api.nvim_list_wins()
local prompt_buf, prompt_win = bridge.open_prompt()
assert(vim.api.nvim_buf_is_valid(prompt_buf), "prompt_buf should be valid")
assert(vim.api.nvim_win_is_valid(prompt_win), "prompt_win should be valid")
assert_eq(prompt_win, initial_win, "open_prompt should reuse the current window")
assert_eq(#vim.api.nvim_list_wins(), initial_win_count, "open_prompt must not create a new split window")
assert_eq(vim.api.nvim_win_get_buf(initial_win), prompt_buf, "current window should display prompt_buf")
assert_eq(vim.api.nvim_buf_get_name(prompt_buf), "opencode://prompt", "prompt buffer name")
assert_eq(vim.bo[prompt_buf].buftype, "acwrite", "prompt buftype")
assert_eq(vim.bo[prompt_buf].filetype, "markdown", "prompt filetype")
local st = bridge.get_state()
assert(st.term_buf and vim.api.nvim_buf_is_valid(st.term_buf), "hidden term_buf should be created")
assert_eq(st.term_win, nil, "term_win should remain hidden initially")
assert_eq(#spawned_terms, 1, "termopen should have been called once")

-- 2. apply_remote_state updates unmodified buffer and refuses to clobber non-empty unsaved edits
local applied = bridge.apply_remote_state("restored $\\beta$", 3)
assert_eq(applied, true, "apply_remote_state on unmodified buffer")
assert_eq(vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false), { "restored $\\beta$" }, "restored buffer lines")
assert_eq(vim.bo[prompt_buf].modified, false, "modified should be false after remote state")

vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { "unsaved draft line" })
vim.bo[prompt_buf].modified = true
local clobbered = bridge.apply_remote_state("should not overwrite", 4)
assert_eq(clobbered, false, "apply_remote_state should not overwrite modified non-empty buffer")
assert_eq(vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false), { "unsaved draft line" }, "draft preserved")

-- 3. submit_prompt sends multi-line LaTeX and replaces buffer with post-submit state, or keeps draft on timeout
vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { "Prove:", "$$", "\\sum_{i=1}^n i = \\frac{n(n+1)}{2}", "$$" })
vim.bo[prompt_buf].modified = true
next_submit_response = { text = "", seq = 5, timedOut = false }
local submit_cb_out = nil
bridge.submit_prompt(function(out)
  submit_cb_out = out
end)
assert_eq(submit_cb_out, { text = "", seq = 5, timedOut = false }, "submit callback result")
assert_eq(
  rpc_calls[#rpc_calls].input.text,
  "Prove:\n$$\n\\sum_{i=1}^n i = \\frac{n(n+1)}{2}\n$$",
  "multi-line LaTeX sent intact"
)
assert_eq(vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false), { "" }, "buffer cleared after normal submit")
assert_eq(vim.bo[prompt_buf].modified, false, "buffer unmarked modified after submit")

-- Simulate /undo restoring previous prompt
vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { "/undo" })
vim.bo[prompt_buf].modified = true
next_submit_response = { text = "Prove:\n$$\n\\sum_{i=1}^n i = \\frac{n(n+1)}{2}\n$$", seq = 6, timedOut = false }
bridge.submit_prompt()
assert_eq(
  vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false),
  { "Prove:", "$$", "\\sum_{i=1}^n i = \\frac{n(n+1)}{2}", "$$" },
  "buffer holds restored prompt after /undo"
)

-- Simulate timeout preserving draft
vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { "keep this draft on timeout" })
vim.bo[prompt_buf].modified = true
next_submit_response = { text = "", seq = 6, timedOut = true }
bridge.submit_prompt()
assert_eq(
  vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false),
  { "keep this draft on timeout" },
  "draft kept on timeout"
)

-- 4. toggle_tui opens and hides the terminal window while keeping term_buf valid
local tbuf1, twin1 = bridge.toggle_tui()
assert(vim.api.nvim_buf_is_valid(tbuf1), "term_buf valid on show")
assert(twin1 and vim.api.nvim_win_is_valid(twin1), "term_win valid on show")
local tbuf2, twin2 = bridge.toggle_tui()
assert(vim.api.nvim_buf_is_valid(tbuf2), "term_buf still valid on hide")
assert_eq(twin2, nil, "term_win nil on hide")

-- 5. ensure_tui respawns opencode2 if the previous terminal job exited while its buffer remained valid
assert_eq(#spawned_terms, 1, "one termopen before exit")
spawned_terms[1].opts.on_exit(4242, 0, "exit")
local tbuf3 = bridge.ensure_tui()
assert(vim.api.nvim_buf_is_valid(tbuf3), "respawned term_buf should be valid")
assert_eq(#spawned_terms, 2, "ensure_tui should respawn after process exit")

-- 6. <leader>ap, <leader>as, <leader>at, and <leader>aw are mapped in normal mode only (never insert or terminal mode)
vim.api.nvim_set_current_buf(prompt_buf)
assert(vim.fn.maparg("<leader>as", "n") ~= "", "<leader>as should be mapped in normal mode")
assert_eq(vim.fn.maparg("<leader>as", "i"), "", "<leader>as must not be mapped in insert mode")
vim.api.nvim_set_current_buf(tbuf3)
assert(vim.fn.maparg("<leader>at", "n") ~= "", "<leader>at should be mapped in normal mode")
assert_eq(vim.fn.maparg("<leader>at", "t"), "", "<leader>at must not be mapped in terminal mode")
assert(vim.fn.maparg("<leader>aw", "n") ~= "", "<leader>aw should be mapped in normal mode")
assert_eq(vim.fn.maparg("<leader>aw", "i"), "", "<leader>aw must not be mapped in insert mode")
assert_eq(vim.fn.maparg("<leader>aw", "t"), "", "<leader>aw must not be mapped in terminal mode")
assert_eq(vim.fn.exists(":OpencodeWeb"), 2, ":OpencodeWeb user command should be registered")

-- 7. open_web runs ~/.config/opencode/bin/oc-web and copies the pairing URL to clipboard
local web_argv = nil
local orig_sys = vim.system
vim.system = function(argv, opts, cb)
  web_argv = argv
  if cb then
    cb({
      code = 0,
      stdout = "Opening OpenCode Web UI: http://127.0.0.1:49374/auth/connect/test-token\n",
      stderr = "",
    })
  end
  return { kill = function() end }
end
local web_out = nil
bridge.open_web(function(out)
  web_out = out
end)
vim.wait(200, function()
  return web_out ~= nil
end)
vim.system = orig_sys
assert(web_argv ~= nil, "open_web should invoke vim.system")
assert(vim.endswith(web_argv[1], "/.config/opencode/bin/oc-web"), "open_web should run bin/oc-web")
assert(web_out and web_out:find("http://127.0.0.1:49374/auth/connect/test-token", 1, true), "open_web callback output")

-- 8. _parse_at_mention extracts standalone @ tokens and splits #start-end ranges, ignoring emails
assert_eq(
  bridge._parse_at_mention("See @lua/plugins/open#10-25"),
  { start_col = 4, raw_query = "lua/plugins/open#10-25", base_query = "lua/plugins/open", range_suffix = "#10-25" },
  "standalone @ mention with line range"
)
assert_eq(
  bridge._parse_at_mention("@init.lua"),
  { start_col = 0, raw_query = "init.lua", base_query = "init.lua", range_suffix = "" },
  "start-of-line @ mention without range"
)
assert_eq(
  bridge._parse_at_mention("email user@anduril.com"),
  nil,
  "mid-word @ in email must return nil"
)
assert_eq(
  bridge._parse_at_mention("no mention here"),
  nil,
  "plain text without @ must return nil"
)

-- 9. _build_completion_items preserves #start-end range in label, filterText, and textEdit
local items = bridge._build_completion_items(
  "Check @lua/plug#10-25",
  2,
  { "lua/plugins/opencode.lua", "README.md" }
)
assert_eq(#items, 1, "only matching path returned")
assert_eq(items[1].label, "@lua/plugins/opencode.lua#10-25", "label includes range")
assert_eq(items[1].filterText, "@lua/plugins/opencode.lua#10-25", "filterText includes range")
assert_eq(
  items[1].textEdit,
  {
    newText = "@lua/plugins/opencode.lua#10-25 ",
    range = {
      start = { line = 2, character = 6 },
      ["end"] = { line = 2, character = 21 },
    },
  },
  "textEdit replaces exact @ token range"
)

-- 10. refresh_files_cache uses rg --files respecting .gitignore and populates files_cache
local rg_argv = nil
local orig_sys_rg = vim.system
vim.system = function(argv, opts, cb)
  rg_argv = argv
  if cb then
    cb({
      code = 0,
      stdout = "./lua/plugins/opencode.lua\nREADME.md\n",
      stderr = "",
    })
  end
  return { kill = function() end }
end
local cached_files = nil
bridge.refresh_files_cache(function(files)
  cached_files = files
end)
vim.wait(200, function()
  return cached_files ~= nil
end)
vim.system = orig_sys_rg
assert(rg_argv ~= nil, "refresh_files_cache should invoke vim.system")
assert_eq(cached_files, { "README.md", "lua/plugins/opencode.lua" }, "normalized and sorted cached files")

-- 11. cmp source is_available() is true only in opencode://prompt and false in markdown/python buffers
local src = bridge._create_cmp_source()
vim.api.nvim_set_current_buf(prompt_buf)
assert_eq(src:is_available(), true, "available in opencode://prompt")

local md_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_name(md_buf, "notes.md")
vim.bo[md_buf].filetype = "markdown"
vim.api.nvim_set_current_buf(md_buf)
assert_eq(src:is_available(), false, "unavailable in normal markdown buffer")

local py_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_name(py_buf, "main.py")
vim.bo[py_buf].filetype = "python"
vim.api.nvim_set_current_buf(py_buf)
assert_eq(src:is_available(), false, "unavailable in python buffer")

-- 12. open_prompt registers opencode_files with cmp and configures buffer-local sources
local registered_sources = {}
local buffer_configs = {}
package.loaded["cmp"] = {
  register_source = function(name, s)
    registered_sources[name] = s
  end,
  setup = {
    buffer = function(cfg)
      table.insert(buffer_configs, { buf = vim.api.nvim_get_current_buf(), cfg = cfg })
    end,
  },
}
bridge.open_prompt()
assert(registered_sources["opencode_files"] ~= nil, "opencode_files source should be registered")
assert(#buffer_configs >= 1, "cmp.setup.buffer should be called for prompt_buf")
assert_eq(buffer_configs[#buffer_configs].buf, prompt_buf, "cmp.setup.buffer called on prompt_buf")
assert_eq(buffer_configs[#buffer_configs].cfg.sources[1].name, "opencode_files", "first buffer source is opencode_files")

local completed_payload = nil
registered_sources["opencode_files"]:complete(
  { context = { cursor = { row = 1, col = 6 }, cursor_before_line = "@read" } },
  function(res)
    completed_payload = res
  end
)
assert(completed_payload ~= nil and #completed_payload.items == 1, "complete() returns matching item from cache")
assert_eq(completed_payload.items[1].label, "@README.md", "complete() matches README.md")

-- 13. submit_prompt clears buffer and resets last_seq even when server seq reset to a lower number after eviction
vim.api.nvim_set_current_buf(prompt_buf)
vim.bo[prompt_buf].modified = false
bridge.apply_remote_state("", 36)
assert_eq(bridge.get_state().last_seq, 36, "last_seq set to 36 before server eviction")

vim.api.nvim_buf_set_lines(prompt_buf, 0, -1, false, { "Prompt after server location eviction" })
vim.bo[prompt_buf].modified = true
next_submit_response = { text = "", seq = 1, timedOut = false }
bridge.submit_prompt()
assert_eq(
  vim.api.nvim_buf_get_lines(prompt_buf, 0, -1, false),
  { "" },
  "buffer must clear after submit even when server seq (1) < previous last_seq (36)"
)
assert_eq(bridge.get_state().last_seq, 1, "last_seq must resync to 1 after server seq reset")

print("ALL TESTS PASSED")
