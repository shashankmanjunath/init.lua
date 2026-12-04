local PROMPT_BUF_NAME = "opencode://prompt"
local TUI_WIN_HEIGHT = 18
local WAIT_RETRY_DELAY_MS = 500

local M = {}

local state = {
  prompt_buf = nil,
  prompt_win = nil,
  term_buf = nil,
  term_win = nil,
  term_job = nil,
  last_seq = 0,
  wait_job = nil,
  stopping = false,
  cwd = nil,
}

function M.get_state()
  return {
    prompt_buf = state.prompt_buf,
    prompt_win = state.prompt_win,
    term_buf = state.term_buf,
    term_win = state.term_win,
    last_seq = state.last_seq,
  }
end

function M._encode_rpc_body(input)
  local payload = input
  if payload == nil or (type(payload) == "table" and vim.tbl_isempty(payload)) then
    payload = vim.empty_dict()
  end
  return vim.json.encode({ input = payload })
end

function M._rpc_call(method, input, on_done)
  local cwd = state.cwd or vim.fn.getcwd()
  local body_json = M._encode_rpc_body(input)
  return vim.system(
    {
      "opencode2",
      "api",
      "post",
      "/api/rpc/nvim_bridge/" .. method,
      "-H",
      "x-opencode-directory:" .. cwd,
      "--data",
      body_json,
    },
    { text = true, cwd = cwd },
    vim.schedule_wrap(function(res)
      if not on_done then
        return
      end
      if res.code ~= 0 or not res.stdout or res.stdout == "" then
        on_done(nil)
        return
      end
      local ok, decoded = pcall(vim.json.decode, res.stdout)
      if not ok or type(decoded) ~= "table" then
        on_done(nil)
        return
      end
      on_done(decoded.output)
    end)
  )
end

function M.ensure_tui()
  state.cwd = state.cwd or vim.fn.getcwd()
  if state.term_buf and vim.api.nvim_buf_is_valid(state.term_buf) and state.term_job ~= nil then
    return state.term_buf
  end
  if state.term_buf and vim.api.nvim_buf_is_valid(state.term_buf) then
    pcall(vim.api.nvim_buf_delete, state.term_buf, { force = true })
    state.term_buf = nil
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_call(buf, function()
    state.term_job = vim.fn.termopen({ "opencode2" }, {
      cwd = state.cwd,
      on_exit = function()
        state.term_job = nil
      end,
    })
  end)
  -- Ensure buftype reflects terminal even when termopen is stubbed in headless tests
  if vim.bo[buf].buftype == "" then
    vim.bo[buf].buftype = "terminal"
  end
  vim.keymap.set("n", "<leader>at", function()
    M.toggle_tui()
  end, { buffer = buf, noremap = true, silent = true, desc = "Toggle OpenCode TUI" })
  state.term_buf = buf
  return buf
end

local function is_buffer_empty(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if #lines == 0 then
    return true
  end
  if #lines == 1 and lines[1] == "" then
    return true
  end
  return false
end

function M.apply_remote_state(text, seq)
  if type(seq) == "number" and seq < state.last_seq then
    return false
  end
  if not (state.prompt_buf and vim.api.nvim_buf_is_valid(state.prompt_buf)) then
    if type(seq) == "number" then
      state.last_seq = seq
    end
    return false
  end
  if vim.bo[state.prompt_buf].modified and not is_buffer_empty(state.prompt_buf) then
    return false
  end
  local lines = vim.split(text or "", "\n", { plain = true })
  vim.api.nvim_buf_set_lines(state.prompt_buf, 0, -1, false, lines)
  vim.bo[state.prompt_buf].modified = false
  if type(seq) == "number" then
    state.last_seq = seq
  end
  return true
end

function M.submit_prompt(callback)
  if not (state.prompt_buf and vim.api.nvim_buf_is_valid(state.prompt_buf)) then
    M.open_prompt()
  else
    M.ensure_tui()
  end
  local lines = vim.api.nvim_buf_get_lines(state.prompt_buf, 0, -1, false)
  local text = table.concat(lines, "\n")
  M._rpc_call("submit", { text = text }, function(out)
    if not out or out.timedOut then
      vim.notify("OpenCode TUI did not respond in time; draft kept", vim.log.levels.WARN)
      if callback then
        callback(out)
      end
      return
    end
    if state.prompt_buf and vim.api.nvim_buf_is_valid(state.prompt_buf) then
      vim.bo[state.prompt_buf].modified = false
    end
    M.apply_remote_state(out.text or "", out.seq or state.last_seq)
    if callback then
      callback(out)
    end
  end)
end

function M.start_wait_loop()
  if state.stopping or state.wait_job ~= nil then
    return
  end
  local function step()
    if state.stopping then
      state.wait_job = nil
      return
    end
    state.wait_job = M._rpc_call("wait", { afterSeq = state.last_seq }, function(out)
      state.wait_job = nil
      if state.stopping then
        return
      end
      if out and type(out.seq) == "number" then
        if out.seq > state.last_seq then
          M.apply_remote_state(out.text or "", out.seq)
        end
        step()
      else
        vim.defer_fn(step, WAIT_RETRY_DELAY_MS)
      end
    end)
  end
  step()
end

function M.open_prompt()
  state.cwd = state.cwd or vim.fn.getcwd()
  M.ensure_tui()

  if not (state.prompt_buf and vim.api.nvim_buf_is_valid(state.prompt_buf)) then
    local buf = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(buf, PROMPT_BUF_NAME)
    vim.bo[buf].buftype = "acwrite"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "markdown"

    vim.api.nvim_create_autocmd("BufWriteCmd", {
      buffer = buf,
      callback = function()
        M.submit_prompt()
      end,
    })

    vim.keymap.set("n", "<leader>as", function()
      M.submit_prompt()
    end, { buffer = buf, noremap = true, silent = true, desc = "Submit OpenCode prompt" })

    state.prompt_buf = buf
  end

  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, state.prompt_buf)
  state.prompt_win = win

  M._rpc_call("get", {}, function(out)
    if out and type(out.seq) == "number" then
      M.apply_remote_state(out.text or "", out.seq)
    end
  end)
  M.start_wait_loop()
  return state.prompt_buf, state.prompt_win
end

function M.toggle_tui()
  local buf = M.ensure_tui()
  if state.term_win and vim.api.nvim_win_is_valid(state.term_win) then
    vim.api.nvim_win_close(state.term_win, false)
    state.term_win = nil
    return buf, nil
  end
  vim.cmd(string.format("botright %dsplit", TUI_WIN_HEIGHT))
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, buf)
  vim.wo[win].winfixheight = true
  state.term_win = win
  vim.cmd("startinsert")
  return buf, win
end

function M.open_web(callback)
  local script = vim.fn.expand("~/.config/opencode/bin/oc-web")
  if vim.fn.executable(script) ~= 1 then
    vim.notify("OpenCode Web helper not found or not executable: " .. script, vim.log.levels.ERROR)
    if callback then
      callback(nil)
    end
    return
  end
  vim.system(
    { script },
    { text = true },
    vim.schedule_wrap(function(res)
      if res.code ~= 0 then
        local err_msg = (res.stderr and res.stderr ~= "") and res.stderr or ("exit code " .. tostring(res.code))
        vim.notify("OpenCode Web failed: " .. vim.trim(err_msg), vim.log.levels.ERROR)
        if callback then
          callback(nil)
        end
        return
      end
      local out = vim.trim(res.stdout or "")
      local url = out:match("https?://[%w%.%-_:]+/auth/connect/[%w%-_%%]+")
      if url then
        pcall(vim.fn.setreg, "+", url)
        pcall(vim.fn.setreg, '"', url)
      end
      if out ~= "" then
        vim.notify(out, vim.log.levels.INFO)
      end
      if callback then
        callback(out)
      end
    end)
  )
end

function M.setup()
  package.loaded["opencode_bridge"] = M

  vim.api.nvim_create_user_command("OpencodeWeb", function()
    M.open_web()
  end, { desc = "Start OpenCode Web UI and print or open pairing URL" })

  vim.keymap.set("n", "<leader>ap", function()
    M.open_prompt()
  end, { noremap = true, silent = true, desc = "Open OpenCode prompt buffer" })

  vim.keymap.set("n", "<leader>as", function()
    M.submit_prompt()
  end, { noremap = true, silent = true, desc = "Submit OpenCode prompt buffer" })

  vim.keymap.set("n", "<leader>at", function()
    M.toggle_tui()
  end, { noremap = true, silent = true, desc = "Toggle OpenCode TUI terminal" })

  vim.keymap.set("n", "<leader>aw", function()
    M.open_web()
  end, { noremap = true, silent = true, desc = "Open OpenCode Web UI" })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    callback = function()
      M.stop()
    end,
  })
end

function M.stop()
  state.stopping = true
  if state.wait_job and state.wait_job.kill then
    pcall(function()
      state.wait_job:kill(9)
    end)
    state.wait_job = nil
  end
  if type(state.term_job) == "number" and state.term_job > 0 then
    pcall(vim.fn.jobstop, state.term_job)
    state.term_job = nil
  end
  if state.term_buf and vim.api.nvim_buf_is_valid(state.term_buf) then
    pcall(vim.api.nvim_buf_delete, state.term_buf, { force = true })
    state.term_buf = nil
  end
end

return {
  dir = vim.fn.stdpath("config"),
  name = "opencode-bridge",
  lazy = false,
  config = function()
    M.setup()
  end,
}
