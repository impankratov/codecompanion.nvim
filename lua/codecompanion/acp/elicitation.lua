local config = require("codecompanion.config")
local jsonrpc = require("codecompanion.utils.jsonrpc")
local question_prompt = require("codecompanion.interactions.chat.helpers.question_prompt")
local utils = require("codecompanion.utils")

local fmt = string.format

local BOOLEAN_VALUES = { Yes = true, No = false }
local REVIEW_LABELS = { SUBMIT = "Submit", EDIT = "Edit answers", DECLINE = "Decline" }
local REVIEW_ACTIONS = {
  [REVIEW_LABELS.SUBMIT] = "accept",
  [REVIEW_LABELS.EDIT] = "edit",
  [REVIEW_LABELS.DECLINE] = "decline",
}

---@class CodeCompanion.ACPElicitation.ReviewOpts
---@field fields: table[]
---@field content: table<string, any>
---@field on_prompt: fun(cancel: fun())
---@field callback: fun(action: string)

---@class CodeCompanion.ACPElicitation.RunOpts
---@field fields: table[]
---@field required: table<string, boolean>
---@field on_prompt: fun(cancel: fun())
---@field callback: fun(result: table)

---@class CodeCompanion.ACPElicitation.AskFieldOpts
---@field field: table
---@field index: number
---@field total: number
---@field is_required: boolean
---@field on_prompt: fun(cancel: fun())
---@field callback: fun(result: table)

local M = {}

local queues = setmetatable({}, { __mode = "k" })

---@param connection CodeCompanion.ACP.Connection
---@return table
local function get_queue(connection)
  local queue = queues[connection]
  if not queue then
    queue = { pending = {}, active = nil }
    queues[connection] = queue
  end
  return queue
end

---@param opts { titled?: table[], plain?: string[] }
---@return { options: table[], labels: table<string, string> }
local function build_choice(opts)
  local options, labels = {}, {}

  for _, opt in ipairs(opts.titled or {}) do
    local label = opt.title or opt.const
    table.insert(options, { label = label, description = opt.description })
    labels[label] = opt.const
  end
  for _, value in ipairs(opts.plain or {}) do
    table.insert(options, { label = value })
    labels[value] = value
  end

  return { options = options, labels = labels }
end

---@param opts { key: string, property: table, question: table }
---@return table
local function build_boolean_field(opts)
  opts.question.options = { { label = "Yes" }, { label = "No" } }
  return {
    key = opts.key,
    question = opts.question,
    allow_custom = false,
    to_value = function(opts)
      local answer = opts.answer
      return BOOLEAN_VALUES[answer]
    end,
  }
end

---@param opts { key: string, property: table, question: table }
---@return table
local function build_numeric_field(opts)
  local is_integer = opts.property.type == "integer"
  opts.question.options = {}
  return {
    key = opts.key,
    question = opts.question,
    to_value = function(opts)
      local answer = opts.answer
      local number = tonumber(answer)
      if number and (not is_integer or number % 1 == 0) then
        return number
      end
    end,
  }
end

---@param opts { key: string, property: table, question: table }
---@return table
local function build_array_field(opts)
  local items = opts.property.items or {}
  local choice = build_choice({ titled = items.anyOf, plain = items.enum })
  opts.question.options = choice.options
  opts.question.multiSelect = true
  return {
    key = opts.key,
    question = opts.question,
    to_value = function(opts)
      local picked = {}
      for _, option_label in ipairs(opts.selected or {}) do
        table.insert(picked, choice.labels[option_label])
      end
      return picked
    end,
  }
end

---@param opts { key: string, property: table, question: table }
---@return table
local function build_string_field(opts)
  local choice = build_choice({ titled = opts.property.oneOf, plain = opts.property.enum })
  opts.question.options = choice.options
  if #choice.options == 0 then
    return {
      key = opts.key,
      question = opts.question,
      to_value = function(answer_opts)
        return answer_opts.answer
      end,
    }
  end
  return {
    key = opts.key,
    question = opts.question,
    allow_custom = false,
    to_value = function(answer_opts)
      return choice.labels[answer_opts.answer]
    end,
  }
end

local FIELD_BUILDERS = {
  boolean = build_boolean_field,
  number = build_numeric_field,
  integer = build_numeric_field,
  array = build_array_field,
}

---@param opts { key: string, property: table }
---@return table
local function build_field(opts)
  local property = opts.property
  local question =
    { header = property.title or opts.key, question = property.description or property.title or opts.key }
  local builder = FIELD_BUILDERS[property.type] or build_string_field
  return builder({ key = opts.key, property = property, question = question })
end

---@param schema table
---@return table[]
local function build_fields(schema)
  local keys = vim.tbl_keys(schema.properties or {})
  table.sort(keys)

  return vim.tbl_map(function(key)
    return build_field({ key = key, property = schema.properties[key] })
  end, keys)
end

---@param opts { message?: string, count: number }
---@return string[]|nil
local function extract_message_questions(opts)
  if not opts.message or opts.count == 0 then
    return nil
  end
  local lines = vim.split(opts.message, "\n", { trimempty = true })
  -- Kimi puts short headers in property titles and joins full question texts into message
  return #lines == opts.count and lines or nil
end

---@param value any
---@return string
local function format_value(value)
  if type(value) == "table" then
    return table.concat(value, ", ")
  end
  return tostring(value)
end

---@param opts { fields: table[], content: table<string, any> }
---@return string
local function build_review_summary(opts)
  local lines = {}
  for _, field in ipairs(opts.fields) do
    if opts.content[field.key] ~= nil then
      table.insert(lines, fmt("- **%s**: %s", field.question.header, format_value(opts.content[field.key])))
    end
  end
  if #lines == 0 then
    table.insert(lines, "No answers selected")
  end
  return table.concat(lines, "\n")
end

---@param chat CodeCompanion.Chat
---@param opts CodeCompanion.ACPElicitation.ReviewOpts
local function ask_review(chat, opts)
  local total = #opts.fields
  local cancel_prompt = question_prompt.ask(chat, {
    title = "**Review answers**",
    index = total,
    total = total,
    question = {
      header = "Review",
      question = build_review_summary({ fields = opts.fields, content = opts.content }),
      options = {
        { label = REVIEW_LABELS.SUBMIT },
        { label = REVIEW_LABELS.EDIT },
        { label = REVIEW_LABELS.DECLINE },
      },
    },
    callback = function(answer)
      opts.callback(REVIEW_ACTIONS[answer] or "cancel")
    end,
  })
  opts.on_prompt(cancel_prompt)
end

---@param chat CodeCompanion.Chat
---@param opts CodeCompanion.ACPElicitation.AskFieldOpts
local function ask_field(chat, opts)
  local field = opts.field
  local cancel_prompt = question_prompt.ask(chat, {
    question = field.question,
    index = opts.index,
    allow_custom = field.allow_custom,
    total = opts.total,
    callback = function(answer, selected)
      local skipped = answer == nil and not (field.question.multiSelect and selected ~= nil)
      if skipped then
        return opts.callback({ action = opts.is_required and "decline" or "skip" })
      end
      local value = field.to_value({ answer = answer, selected = selected })
      if value == nil then
        utils.notify(fmt("Please enter a valid number for '%s'", field.question.header), vim.log.levels.WARN)
        return opts.callback({ action = "retry" })
      end
      opts.callback({ action = "answer", value = value })
    end,
  })
  opts.on_prompt(cancel_prompt)
end

---@param chat CodeCompanion.Chat
---@param opts CodeCompanion.ACPElicitation.RunOpts
local function run_form(chat, opts)
  local fields = opts.fields
  local content = vim.empty_dict()
  local ask_index

  local function show_review()
    ask_review(chat, {
      fields = fields,
      content = content,
      on_prompt = opts.on_prompt,
      callback = function(action)
        if action == "edit" then
          content = vim.empty_dict()
          return ask_index(1)
        end
        if action == "accept" then
          return opts.callback({ action = "accept", content = content })
        end
        opts.callback({ action = action })
      end,
    })
  end

  ask_index = function(index)
    if index > #fields then
      return show_review()
    end
    local field = fields[index]
    ask_field(chat, {
      field = field,
      index = index,
      total = #fields,
      is_required = opts.required[field.key] == true,
      on_prompt = opts.on_prompt,
      callback = function(result)
        if result.action == "decline" then
          return opts.callback({ action = "decline" })
        end
        if result.action ~= "retry" then
          content[field.key] = result.value
        end
        ask_index(result.action == "retry" and index or index + 1)
      end,
    })
  end

  ask_index(1)
end

---@param opts { schema: table, message?: string }
---@return { fields: table[], texts?: string[] }
local function build_form_fields(opts)
  local fields = build_fields(opts.schema)
  local texts = extract_message_questions({ message = opts.message, count = #fields })
  for i, text in ipairs(texts or {}) do
    fields[i].question.question = text
  end
  return { fields = fields, texts = texts }
end

---@param chat CodeCompanion.Chat
---@param opts { adapter: table, message?: string }
local function add_intro_message(chat, opts)
  local name = opts.adapter.formatted_name or opts.adapter.name
  local lines = { fmt("**%s** is asking for input", name) }
  if opts.message and opts.message ~= "" then
    table.insert(lines, "")
    table.insert(lines, opts.message)
  end
  chat:add_buf_message({ role = config.constants.LLM_ROLE, content = table.concat(lines, "\n") })
end

local start_next

---@param connection CodeCompanion.ACP.Connection
---@param opts { item: table, chat: CodeCompanion.Chat }
local function start_form(connection, opts)
  local item = opts.item
  local chat = opts.chat
  local params = item.params
  local queue = get_queue(connection)
  local required = {}
  for _, key in ipairs(params.requestedSchema.required or {}) do
    required[key] = true
  end

  queue.active = item
  item.cancel_prompt = nil
  item.respond = function(result)
    if item.done then
      return
    end
    item.done = true
    queue.active = nil
    connection:send_result(item.id, result)
    start_next(connection)
  end

  vim.schedule(function()
    if item.done then
      return
    end
    local form = build_form_fields({ schema = params.requestedSchema, message = params.message })
    local intro_message
    if not form.texts then
      intro_message = params.message
    end
    add_intro_message(chat, { adapter = connection.adapter, message = intro_message })
    run_form(chat, {
      fields = form.fields,
      required = required,
      on_prompt = function(cancel_prompt)
        item.cancel_prompt = cancel_prompt
      end,
      callback = item.respond,
    })
  end)
end

---@param connection CodeCompanion.ACP.Connection
start_next = function(connection)
  local queue = get_queue(connection)
  if queue.active or #queue.pending == 0 then
    return
  end

  local item = table.remove(queue.pending, 1)
  local chat = connection.chat
  if not chat or not vim.api.nvim_buf_is_valid(chat.bufnr) then
    connection:send_result(item.id, { action = "cancel" })
    return start_next(connection)
  end

  start_form(connection, { item = item, chat = chat })
end

---Cancel active and queued elicitations, optionally scoped to one session
---@param connection CodeCompanion.ACP.Connection
---@param opts? { session_id?: string }
---@return nil
function M.cancel(connection, opts)
  opts = opts or {}
  local queue = queues[connection]
  if not queue then
    return
  end

  local remaining = {}
  for _, item in ipairs(queue.pending) do
    if not opts.session_id or item.params.sessionId == opts.session_id then
      connection:send_result(item.id, { action = "cancel" })
    else
      table.insert(remaining, item)
    end
  end
  queue.pending = remaining

  local active = queue.active
  if active and (not opts.session_id or active.params.sessionId == opts.session_id) then
    if active.cancel_prompt then
      active.cancel_prompt()
    end
    active.respond({ action = "cancel" })
  end
end

---Handle an elicitation/create request from the agent
---@param connection CodeCompanion.ACP.Connection
---@param opts { id: number, params: table }
---@return nil
function M.handle(connection, opts)
  local id, params = opts.id, opts.params
  if params.mode ~= "form" then
    return connection:send_error(id, "Only form elicitation mode is supported", jsonrpc.errors.INVALID_PARAMS)
  end

  local queue = get_queue(connection)
  table.insert(queue.pending, { id = id, params = params })
  start_next(connection)
end

return M
