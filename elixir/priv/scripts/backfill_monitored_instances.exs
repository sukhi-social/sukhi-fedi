# One-shot: make every existing watcher `Account` the watcher of its
# domain's Server record (`SukhiFedi.Views.Server`), where it isn't yet.
# Safe to run multiple times (a watched domain keeps its watcher).
#
#   bin/sukhi_fedi eval 'SukhiFedi.Release.run_script("backfill_monitored_instances")'
import Ecto.Query, only: [from: 2]

alias SukhiFedi.AccountRepo
alias SukhiFedi.Addons.NodeinfoMonitor
alias SukhiFedi.Schema.Account

from(a in Account, where: not is_nil(a.monitored_domain))
|> AccountRepo.all()
|> Enum.map(&NodeinfoMonitor.watch(&1.monitored_domain, &1.id))
