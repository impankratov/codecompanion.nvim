local config = require("codecompanion.config")
local keymaps = require("codecompanion.utils.keymaps")
local ui_utils = require("codecompanion.utils.ui")
local utils = require("codecompanion.utils")

local api = vim.api
local fmt = string.format

local CONSTANTS = {
  MAX_OPTIONS = 9,

  YES_KEY = "g1",
  NO_KEY = "g2",
  SKIP_KEY = "gs",
  CUSTOM_ANSWER_KEY = "gc",

  DESC = "CodeCompanion question",
}

CONSTANTS.DESC_CUSTOM_ANSWER = CONSTANTS.DESC .. ": write a custom answer"
CONSTANTS.DESC_SKIP = CONSTANTS.DESC .. ": skip this question"

local question_id = 0

---@alias CodeCompanion.QuestionPromptCallback fun(answer: string|nil, selected?: string[])

---@class CodeCompanion.QuestionPromptOpts
---@field question table
---@field index number
---@field total number
---@field title?: string
---@field allow_custom?: boolean
---@field callback CodeCompanion.QuestionPromptCallback

---@class CodeCompanion.QuestionPromptMultiSelectBind
---@field chat CodeCompanion.Chat
---@field options table[]
---@field include_line number|nil
---@field bind fun(lhs: string, callback: function, desc: string)
---@field finish CodeCompanion.QuestionPromptCallback
---@field skip function

---@class CodeCompanion.QuestionPromptSingleSelectBind
---@field options table[]
---@field bind fun(lhs: string, callback: function, desc: string)
---@field finish fun(answer: string|nil)
---@field custom_answer?: function

---@class CodeCompanion.QuestionPromptHandlers
---@field finish CodeCompanion.QuestionPromptCallback
---@field custom_answer function
---@field skip function
---@field cancel function

---@class CodeCompanion.QuestionPromptHandlersOpts
---@field chat CodeCompanion.Chat
---@field bufnr number
---@field id number
---@field overrides table[]
---@field header string
---@field callback CodeCompanion.QuestionPromptCallback

---@class CodeCompanion.QuestionPromptBindArgs
---@field chat CodeCompanion.Chat
---@field question table
---@field include_line number|nil
---@field overrides table[]
---@field allow_custom: boolean
---@field handlers CodeCompanion.QuestionPromptHandlers

---@class CodeCompanion.Chat.QuestionPrompt
local M = {}

---@param option table
---@return string
local function format_label(option)
  local label = option.label
  if option.recommended then
    label = label .. " (recommended)"
  end
  if option.description then
    label = label .. " - " .. option.description
  end
  return label
end

---Build the line that shows which option is being answered in a multi-select question
---@param label string
---@return string
local function include_prompt(label)
  return fmt("Include '%s'?", label)
end

---Build the markdown lines for a question
---@param opts { question: table, index: number, total: number, title?: string, allow_custom?: boolean }
---@return string[]
local function build_lines(opts)
  local question = opts.question
  local options = question.options or {}

  local header = opts.title or fmt("**Question %d of %d**", opts.index, opts.total)
  if question.multiSelect then
    header = header .. " (select multiple)"
  end

  local lines = { "", "", "---", header, "", question.question, "" }

  if #options == 0 then
    table.insert(lines, fmt("- `%s` - Write your answer", CONSTANTS.CUSTOM_ANSWER_KEY))
    table.insert(lines, fmt("- `%s` - Skip this question", CONSTANTS.SKIP_KEY))
    table.insert(lines, "")
    return lines
  end

  if question.multiSelect then
    for _, option in ipairs(options) do
      table.insert(lines, "- " .. format_label(option))
    end
    table.insert(lines, "")
    table.insert(
      lines,
      fmt("`%s` Yes · `%s` No · `%s` Skip question", CONSTANTS.YES_KEY, CONSTANTS.NO_KEY, CONSTANTS.SKIP_KEY)
    )
    table.insert(lines, "")

    -- NOTE: The line must stay last: its line number is tracked so it can be updated in place
    table.insert(lines, include_prompt(options[1].label))
    return lines
  end

  table.insert(lines, "Please select an option:")
  for i = 1, math.min(#options, CONSTANTS.MAX_OPTIONS) do
    table.insert(lines, fmt("- `g%d` - %s", i, format_label(options[i])))
  end
  if opts.allow_custom ~= false then
    table.insert(lines, fmt("- `%s` - Write a custom answer", CONSTANTS.CUSTOM_ANSWER_KEY))
  end
  table.insert(lines, fmt("- `%s` - Skip this question", CONSTANTS.SKIP_KEY))
  table.insert(lines, "")
  return lines
end

---Add the answer summary to the chat buffer
---@param chat CodeCompanion.Chat
---@param opts? { answer?: string }
local function add_summary(chat, opts)
  opts = opts or {}
  local icons = config.display.chat.icons
  if opts.answer then
    return chat:add_buf_message(
      { content = fmt("%sYou answered: %s\n\n---\n", icons.tool_success, opts.answer) },
      { _icon_info = { has_icon = true, status = "completed" } }
    )
  end

  chat:add_buf_message(
    { content = fmt("%sYou skipped this question\n\n---\n", icons.tool_failure) },
    { _icon_info = { has_icon = true, status = "failed" } }
  )
end

---Bind keymaps for a multi-select question, advancing through each option in turn
---@param prompt CodeCompanion.QuestionPromptMultiSelectBind
local function bind_multi_select(prompt)
  local selected = {}
  local option_index = 1

  -- Ensure the summary message is on its own line
  local function clear_include_line()
    if prompt.include_line then
      prompt.chat:update_buf_line({ line_number = prompt.include_line, content = "" })
    end
  end

  local function advance()
    option_index = option_index + 1
    if option_index > #prompt.options then
      clear_include_line()
      return prompt.finish(#selected > 0 and table.concat(selected, ", ") or nil, selected)
    end
    if prompt.include_line then
      prompt.chat:update_buf_line({
        line_number = prompt.include_line,
        content = include_prompt(prompt.options[option_index].label),
      })
    end
  end

  prompt.bind(CONSTANTS.YES_KEY, function()
    table.insert(selected, prompt.options[option_index].label)
    advance()
  end, CONSTANTS.DESC .. ": include this option")
  prompt.bind(CONSTANTS.NO_KEY, advance, CONSTANTS.DESC .. ": exclude this option")
  prompt.bind(CONSTANTS.SKIP_KEY, function()
    clear_include_line()
    prompt.skip()
  end, CONSTANTS.DESC_SKIP)
end

---Bind keymaps for a single-select question
---@param prompt CodeCompanion.QuestionPromptSingleSelectBind
local function bind_single_select(prompt)
  for i = 1, math.min(#prompt.options, CONSTANTS.MAX_OPTIONS) do
    prompt.bind("g" .. i, function()
      prompt.finish(prompt.options[i].label)
    end, CONSTANTS.DESC .. ": " .. prompt.options[i].label)
  end
  if prompt.custom_answer then
    prompt.bind(CONSTANTS.CUSTOM_ANSWER_KEY, prompt.custom_answer, CONSTANTS.DESC_CUSTOM_ANSWER)
  end
end

---@param opts CodeCompanion.QuestionPromptHandlersOpts
---@return CodeCompanion.QuestionPromptHandlers
local function build_handlers(opts)
  local resolved = false
  local function take_once()
    if resolved then
      return false
    end
    resolved = true
    for _, override in ipairs(opts.overrides) do
      override:restore()
    end
    return true
  end
  local function finish(answer, selected)
    if not take_once() then
      return
    end
    add_summary(opts.chat, { answer = answer })
    utils.fire("ToolQuestionAnswered", {
      answer = answer,
      bufnr = opts.bufnr,
      header = opts.header,
      id = opts.id,
      skipped = answer == nil,
    })
    opts.callback(answer, selected)
  end

  local function custom_answer()
    vim.ui.input({ prompt = "Answer: " }, function(input)
      -- A cancelled input leaves the question active so the user can still press another key
      if input and input ~= "" then
        finish(input)
      end
    end)
  end

  local function cancel()
    take_once()
  end

  return {
    finish = finish,
    custom_answer = custom_answer,
    skip = function()
      finish(nil)
    end,
    cancel = cancel,
  }
end

---@param opts CodeCompanion.QuestionPromptBindArgs
local function bind_question(opts)
  local options = opts.question.options or {}
  local handlers = opts.handlers
  local function bind(lhs, callback, desc)
    for _, override in ipairs(opts.overrides) do
      override:set(lhs, callback, { desc = desc })
    end
  end
  if #options == 0 then
    bind(CONSTANTS.SKIP_KEY, handlers.skip, CONSTANTS.DESC_SKIP)
    bind(CONSTANTS.CUSTOM_ANSWER_KEY, handlers.custom_answer, CONSTANTS.DESC_CUSTOM_ANSWER)
    return
  end
  if opts.question.multiSelect then
    return bind_multi_select({
      chat = opts.chat,
      options = options,
      include_line = opts.include_line,
      bind = bind,
      finish = handlers.finish,
      skip = handlers.skip,
    })
  end
  bind(CONSTANTS.SKIP_KEY, handlers.skip, CONSTANTS.DESC_SKIP)
  local custom_answer = handlers.custom_answer
  if not opts.allow_custom then
    custom_answer = nil
  end
  bind_single_select({
    options = options,
    bind = bind,
    finish = handlers.finish,
    custom_answer = custom_answer,
  })
end

---Present a question in the chat buffer and resolve the answer through keymaps
---@param chat CodeCompanion.Chat
---@param opts CodeCompanion.QuestionPromptOpts
---@return fun() Cancel the prompt, restoring the chat keymaps without calling back
function M.ask(chat, opts)
  local bufnr = chat.bufnr
  if not api.nvim_buf_is_valid(bufnr) then
    opts.callback(nil)
    return function() end
  end

  question_id = question_id + 1
  local id = question_id
  local last_line = chat:add_buf_message({
    role = config.constants.LLM_ROLE,
    content = table.concat(build_lines(opts), "\n"),
  })

  utils.fire("ToolQuestionAsked", {
    bufnr = bufnr,
    header = opts.question.header,
    id = id,
    index = opts.index,
    question = opts.question.question,
    total = opts.total,
  })

  if config.interactions.chat.tools.opts.notify_on_approval and not ui_utils.buf_is_active(bufnr) then
    utils.notify("The LLM has a question for you")
  end

  local overrides = vim.tbl_map(keymaps.Override.new, chat.prompt:get_bufnrs())
  local handlers = build_handlers({
    chat = chat,
    bufnr = bufnr,
    id = id,
    overrides = overrides,
    header = opts.question.header,
    callback = opts.callback,
  })

  bind_question({
    chat = chat,
    question = opts.question,
    include_line = last_line,
    overrides = overrides,
    allow_custom = opts.allow_custom ~= false,
    handlers = handlers,
  })

  return handlers.cancel
end

return M
