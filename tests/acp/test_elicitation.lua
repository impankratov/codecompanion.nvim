local h = require("tests.helpers")

local new_set = MiniTest.new_set

local child = MiniTest.new_child_neovim()
local T = new_set({
  hooks = {
    pre_case = function()
      h.child_start(child)
      child.lua([[
        h = require("tests.helpers")
        chat = h.setup_chat_buffer()
        wire = {}

        local adapter = {
          name = "test_acp",
          formatted_name = "Test Agent",
          type = "acp",
          parameters = {
            protocolVersion = 1,
            clientCapabilities = { fs = { readTextFile = true, writeTextFile = true } },
          },
        }
        connection = require("codecompanion.acp").new({
          adapter = adapter,
          chat = chat,
          session_id = "sess_1",
        })
        connection.write_message = function(_, data)
          table.insert(wire, vim.json.decode(data))
          return true
        end

        function _G.send_elicitation(id, params)
          connection:handle_incoming_request_or_notification({
            jsonrpc = "2.0",
            id = id,
            method = "elicitation/create",
            params = vim.tbl_extend("force", { sessionId = "sess_1", mode = "form" }, params or {}),
          })
        end

        function _G.wait_for_keymap(lhs, previous)
          local found
          vim.wait(2000, function()
            for _, map in ipairs(vim.api.nvim_buf_get_keymap(chat.bufnr, "n")) do
              if map.lhs == lhs
                and map.callback
                and map.callback ~= previous
                and map.desc
                and map.desc:find("CodeCompanion question", 1, true) == 1
              then
                found = map.callback
                return true
              end
            end
            return false
          end, 20)
          assert(found, "Expected question keymap `" .. lhs .. "` to be set on the chat buffer")
          return found
        end

        function _G.press(lhs, previous)
          local callback = _G.wait_for_keymap(lhs, previous)
          callback()
          return callback
        end

        function _G.find_response(id)
          for _, msg in ipairs(wire) do
            if msg.id == id then
              return msg
            end
          end
        end

        function _G.buffer_text()
          return table.concat(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false), "\n")
        end
      ]])
    end,
    post_case = function()
      child.lua([[
        h.teardown_chat_buffer()
      ]])
    end,
    post_once = child.stop,
  },
})

T["Elicitation"] = new_set()

T["Elicitation"]["submits the const of a oneOf option after review"] = function()
  child.lua([[
    send_elicitation(42, {
      message = "How should I approach this?",
      requestedSchema = {
        type = "object",
        properties = {
          strategy = {
            type = "string",
            title = "Strategy",
            oneOf = {
              { const = "conservative", title = "Safe mode", description = "Low risk" },
              { const = "balanced", title = "Balanced mode", description = "Medium risk" },
            },
          },
        },
        required = { "strategy" },
      },
    })

    press("g2")
    press("g1")
  ]])

  h.eq(child.lua_get([[_G.find_response(42)]]), {
    jsonrpc = "2.0",
    id = 42,
    result = {
      action = "accept",
      content = { strategy = "balanced" },
    },
  })
  local buffer = child.lua_get([[_G.buffer_text()]])
  h.expect_contains("Strategy", buffer)
end

T["Elicitation"]["asks questions in sequence and re-asks them when the review is edited"] = function()
  child.lua([[
    send_elicitation(43, {
      message = "Configure the build",
      requestedSchema = {
        type = "object",
        properties = {
          color = { type = "string", title = "Color", enum = { "red", "blue" } },
          size = { type = "string", title = "Pick a size", enum = { "small", "large" } },
        },
        required = { "color", "size" },
      },
    })

    local q1_g1 = _G.wait_for_keymap("g1")
    assert(_G.buffer_text():find("Color", 1, true), "first question must be shown")
    assert(not _G.buffer_text():find("Pick a size", 1, true), "second question must wait for the first answer")
    q1_g1()

    local q2_g1 = press("g1", q1_g1)
    local review_edit = press("g2", q2_g1)

    local reask_q1_g2 = press("g2", review_edit)
    local reask_q2_g2 = press("g2", reask_q1_g2)
    press("g1", reask_q2_g2)
  ]])

  h.eq(child.lua_get([[_G.find_response(43)]]), {
    jsonrpc = "2.0",
    id = 43,
    result = {
      action = "accept",
      content = { color = "blue", size = "large" },
    },
  })
end

T["Elicitation"]["submits a multi-select array as a list of values"] = function()
  child.lua([[
    send_elicitation(44, {
      requestedSchema = {
        type = "object",
        properties = {
          modules = {
            type = "array",
            title = "Modules",
            items = {
              anyOf = {
                { const = "core", title = "Core" },
                { const = "io,net", title = "IO, network" },
                { const = "ui", title = "UI" },
              },
            },
          },
        },
        required = { "modules" },
      },
    })

    press("g1") -- include Core
    press("g1") -- include IO, network
    press("g2") -- exclude UI
    press("g1") -- submit review
  ]])

  h.eq(child.lua_get([[_G.find_response(44)]]), {
    jsonrpc = "2.0",
    id = 44,
    result = {
      action = "accept",
      content = { modules = { "core", "io,net" } },
    },
  })
end

T["Elicitation"]["submits booleans, numbers, integers and free text as JSON types"] = function()
  child.lua([[
    local inputs = { "7", "Web server", "0.25" }
    vim.ui.input = function(_, callback)
      callback(table.remove(inputs, 1))
    end

    send_elicitation(45, {
      requestedSchema = {
        type = "object",
        properties = {
          count = { type = "integer", title = "Count" },
          enabled = { type = "boolean", title = "Enabled" },
          name = { type = "string", title = "Name" },
          ratio = { type = "number", title = "Ratio" },
        },
        required = { "count", "enabled", "name", "ratio" },
      },
    })

    press("gc")
    press("g2")
    press("gc")
    press("gc")
    press("g1")
  ]])

  h.eq(child.lua_get([[_G.find_response(45)]]), {
    jsonrpc = "2.0",
    id = 45,
    result = {
      action = "accept",
      content = { count = 7, enabled = false, name = "Web server", ratio = 0.25 },
    },
  })
end

T["Elicitation"]["re-asks a numeric question when the input is not a number"] = function()
  child.lua([[
    local inputs = { "seven", "5" }
    vim.ui.input = function(_, callback)
      callback(table.remove(inputs, 1))
    end

    send_elicitation(46, {
      requestedSchema = {
        type = "object",
        properties = {
          count = { type = "integer", title = "Count" },
        },
        required = { "count" },
      },
    })

    press("gc")
    press("gc")
    press("g1")
  ]])

  h.eq(child.lua_get([[_G.find_response(46)]]).result, {
    action = "accept",
    content = { count = 5 },
  })
end

T["Elicitation"]["omits a skipped OPTIONAL question from the answers"] = function()
  child.lua([[
    send_elicitation(47, {
      requestedSchema = {
        type = "object",
        properties = {
          opt_in = { type = "string", title = "Opt in", enum = { "yes_opt", "no_opt" } },
          required_key = { type = "string", title = "Required choice", enum = { "a", "b" } },
        },
        required = { "required_key" },
      },
    })

    press("gs")
    press("g2")
    press("g1")
  ]])

  h.eq(child.lua_get([[_G.find_response(47)]]).result, {
    action = "accept",
    content = { required_key = "b" },
  })
end

T["Elicitation"]["declines the form when a REQUIRED question is skipped"] = function()
  child.lua([[
    send_elicitation(48, {
      requestedSchema = {
        type = "object",
        properties = {
          required_key = { type = "string", title = "Required choice", enum = { "a", "b" } },
        },
        required = { "required_key" },
      },
    })

    press("gs")
  ]])

  h.eq(child.lua_get([[_G.find_response(48)]]).result, { action = "decline" })
end

T["Elicitation"]["cancels the form when the review is skipped"] = function()
  child.lua([[
    send_elicitation(49, {
      requestedSchema = {
        type = "object",
        properties = {
          choice = { type = "string", title = "Choice", enum = { "a", "b" } },
        },
        required = { "choice" },
      },
    })

    press("g1")
    press("gs")
  ]])

  h.eq(child.lua_get([[_G.find_response(49)]]).result, { action = "cancel" })
end

T["Elicitation"]["declines the form when Decline is chosen on review"] = function()
  child.lua([[
    send_elicitation(50, {
      requestedSchema = {
        type = "object",
        properties = {
          choice = { type = "string", title = "Choice", enum = { "a", "b" } },
        },
        required = { "choice" },
      },
    })

    press("g1")
    press("g3")
  ]])

  h.eq(child.lua_get([[_G.find_response(50)]]).result, { action = "decline" })
end

T["Elicitation"]["rejects an unadvertised elicitation mode with invalid params"] = function()
  child.lua([[
    send_elicitation(51, { mode = "url", url = "https://example.com" })
  ]])

  local response = child.lua_get([[_G.find_response(51)]])
  h.eq(response.error.code, -32602)
  h.eq(response.result, nil)
end

T["Elicitation"]["presents concurrent elicitations one at a time"] = function()
  child.lua([[
    send_elicitation(52, {
      requestedSchema = {
        type = "object",
        properties = { first = { type = "string", title = "First topic", enum = { "a1", "a2" } } },
      },
    })
    send_elicitation(53, {
      requestedSchema = {
        type = "object",
        properties = { second = { type = "string", title = "Second topic", enum = { "b1", "b2" } } },
      },
    })

    local first_cb = _G.wait_for_keymap("g1")
    assert(_G.buffer_text():find("First topic", 1, true))
    assert(not _G.buffer_text():find("Second topic", 1, true), "second elicitation must wait for the first")
    first_cb()
    press("g1", first_cb) -- submit first form's review

    press("g2") -- choose b2 in second form
    press("g1") -- submit second form's review
  ]])

  h.eq(child.lua_get([[_G.find_response(52)]]).result, {
    action = "accept",
    content = { first = "a1" },
  })
  h.eq(child.lua_get([[_G.find_response(53)]]).result, {
    action = "accept",
    content = { second = "b2" },
  })
end

T["Elicitation"]["restores chat keymaps without answering on process exit"] = function()
  child.lua([[
    send_elicitation(54, {
      requestedSchema = {
        type = "object",
        properties = { topic = { type = "string", title = "Topic", enum = { "x", "y" } } },
      },
    })

    _G.wait_for_keymap("g1")()
    _G.wait_for_keymap("g1") -- review prompt is up
    connection:handle_process_exit(0, 0)

    local question_maps = 0
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(chat.bufnr, "n")) do
      if map.desc and map.desc:find("CodeCompanion question", 1, true) == 1 then
        question_maps = question_maps + 1
      end
    end
    assert(question_maps == 0, "expected question keymaps to be restored on process exit, got " .. question_maps)
  ]])
end

T["Elicitation"]["submits an empty array when every multi-select option is excluded"] = function()
  child.lua([[
    send_elicitation(55, {
      requestedSchema = {
        type = "object",
        properties = {
          modules = {
            type = "array",
            title = "Modules",
            items = { enum = { "core", "ui" } },
          },
        },
        required = { "modules" },
      },
    })

    press("g2") -- exclude core
    press("g2") -- exclude ui
    press("g1") -- submit review
  ]])

  h.eq(child.lua_get([[_G.find_response(55)]]).result, {
    action = "accept",
    content = { modules = {} },
  })
end

T["Elicitation"]["encodes an all-skipped optional form's content as an empty JSON object"] = function()
  child.lua([[
    send_elicitation(56, {
      requestedSchema = {
        type = "object",
        properties = {
          opt_in = { type = "string", title = "Opt in", enum = { "yes_opt" } },
        },
      },
    })

    press("gs")
    press("g1")
  ]])

  local encoded = child.lua_get([[vim.json.encode(_G.find_response(56).result.content)]])
  h.eq(encoded, "{}")
end

T["Elicitation"]["DOES NOT offer a custom answer on choice questions, but DOES on free text"] = function()
  child.lua([[
    send_elicitation(57, {
      requestedSchema = {
        type = "object",
        properties = {
          choice = {
            type = "string",
            title = "Fixed choice",
            oneOf = {
              { const = "opt_a", title = "Choice A" },
              { const = "opt_b", title = "Choice B" },
            },
          },
          custom = {
            type = "string",
            title = "Free text",
            description = "Type anything",
          },
        },
        required = { "choice", "custom" },
      },
    })

    _G.wait_for_keymap("g1")
  ]])

  local choice_ui = child.lua_get([[(function()
    local gc_found = false
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(chat.bufnr, "n")) do
      if map.lhs == "gc" and map.desc and map.desc:find("CodeCompanion question", 1, true) == 1 then
        gc_found = true
      end
    end
    return { gc = gc_found, custom = _G.buffer_text():find("Write a custom answer", 1, true) ~= nil }
  end)()]])
  h.eq(choice_ui.gc, false)
  h.eq(choice_ui.custom, false)

  child.lua([[press("g2")]]) -- pick Choice B, moving to free-text question

  local text_ui = child.lua_get([[(function()
    local gc_found = false
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(chat.bufnr, "n")) do
      if map.lhs == "gc" and map.desc and map.desc:find("CodeCompanion question", 1, true) == 1 then
        gc_found = true
      end
    end
    return { gc = gc_found, text = _G.buffer_text():find("Write your answer", 1, true) ~= nil }
  end)()]])
  h.eq(text_ui.gc, true)
  h.eq(text_ui.text, true)
end

T["Elicitation"]["shows the agent name and request message before asking"] = function()
  child.lua([[
    send_elicitation(58, {
      message = "Pick a deployment target",
      requestedSchema = {
        type = "object",
        properties = {
          env = { type = "string", title = "Environment", enum = { "prod", "stage" } },
        },
        required = { "env" },
      },
    })

    _G.wait_for_keymap("g1")
  ]])

  local buffer = child.lua_get([[_G.buffer_text()]])
  h.expect_contains("Test Agent", buffer)
  h.expect_contains("Pick a deployment target", buffer)
end

T["Elicitation"]["answers a multi-question Kimi-shaped schema with q0 and q1 keys"] = function()
  child.lua([[
    send_elicitation(59, {
      message = "Pick branch?\nAlso push?",
      toolCallId = "tool_1",
      requestedSchema = {
        type = "object",
        properties = {
          q0 = {
            type = "string",
            title = "Git",
            description = "Keep the commits?",
            oneOf = {
              { const = "Drop", title = "Drop", description = "Drop them" },
              { const = "Push as-is", title = "Push as-is", description = "Push everything" },
            },
          },
          q1 = {
            type = "string",
            title = "HA repo",
            oneOf = {
              { const = "No", title = "No" },
              { const = "Yes, push HA main", title = "Yes, push HA main" },
            },
          },
        },
        required = { "q0", "q1" },
      },
    })

    press("g2") -- second option of q0
    press("g2") -- second option of q1
    press("g1") -- submit review
  ]])

  h.eq(child.lua_get([[_G.find_response(59)]]).result, {
    action = "accept",
    content = { q0 = "Push as-is", q1 = "Yes, push HA main" },
  })
end

T["Elicitation"]["DOES NOT offer a custom answer on the review screen"] = function()
  local result = child.lua([[
    send_elicitation(61, {
      requestedSchema = {
        type = "object",
        properties = {
          choice = { type = "string", title = "Choice", enum = { "a", "b" } },
        },
        required = { "choice" },
      },
    })

    local pick_cb = press("g1")
    local review_g1 = _G.wait_for_keymap("g1", pick_cb)
    local gc_found = false
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(chat.bufnr, "n")) do
      if map.lhs == "gc" and map.desc and map.desc:find("CodeCompanion question", 1, true) == 1 then
        gc_found = true
      end
    end

    review_g1()
    return { gc = gc_found, response = _G.find_response(61) }
  ]])

  h.eq(result.gc, false)
  h.eq(result.response.result, {
    action = "accept",
    content = { choice = "a" },
  })
end

T["Elicitation"]["renders fields from schema descriptions without replacing them from message lines"] = function()
  child.lua([[
    send_elicitation(60, {
      message = "Which test color?\nWhich test size?",
      requestedSchema = {
        type = "object",
        properties = {
          q0 = { type = "string", title = "TestColor", description = "Preferred color", enum = { "Red", "Green" } },
          q1 = { type = "string", title = "TestSize", enum = { "Small", "Medium" } },
        },
        required = { "q0", "q1" },
      },
    })

    _G.wait_for_keymap("g1")
  ]])

  local body_line = child.lua_get([[(function()
    local lines = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
    for i, line in ipairs(lines) do
      if line:find("Question 1 of 2", 1, true) then
        for j = i + 1, #lines do
          if lines[j] ~= "" then
            return lines[j]
          end
        end
      end
    end
  end)()]])

  h.eq(body_line, "Preferred color")
end

return T
