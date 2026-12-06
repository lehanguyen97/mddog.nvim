if vim.g.loaded_mddog then
  return
end
vim.g.loaded_mddog = 1

local subs = { 'open', 'close', 'toggle', 'full', 'focus', 'refresh', 'status' }

vim.api.nvim_create_user_command('Mddog', function(opts)
  local mdd = require 'mddog'
  local sub = opts.args ~= '' and opts.args or 'toggle'
  if sub == 'open' then
    mdd.open()
  elseif sub == 'close' then
    mdd.close()
  elseif sub == 'toggle' then
    mdd.toggle()
  elseif sub == 'full' then
    mdd.full()
  elseif sub == 'focus' then
    mdd.toggle_focus()
  elseif sub == 'refresh' then
    mdd.refresh()
  elseif sub == 'status' then
    print(vim.inspect(mdd.status()))
  else
    vim.notify('mddog: unknown subcommand ' .. sub, vim.log.levels.ERROR)
  end
end, {
  nargs = '?',
  complete = function(lead)
    return vim.tbl_filter(function(s)
      return vim.startswith(s, lead)
    end, subs)
  end,
  desc = 'mddog: live mdd Markdown preview in one tab',
})
