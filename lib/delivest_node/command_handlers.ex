defmodule DelivestNode.CommandHandlers do
  @moduledoc "Static dispatch for protocol v1 commands. Every effectful action is explicit."

  alias DelivestNode.{
    Backup,
    Compose,
    Deletion,
    Domains,
    Managed,
    Protection,
    RestartGuard,
    Update
  }

  @actions ~w(status start stop diagnostics backup backup_database domain_prepare domain_release domain_activate domain_rollback instance_create instance_cleanup instance_delete instance_update protection_http_apply_v1 protection_http_revoke_v1)
  @domain_actions ~w(domain_prepare domain_release domain_activate domain_rollback)

  def actions, do: @actions

  def perform(%{"action" => action, "args" => args}, instance, channel, id) do
    progress = fn stage -> send(channel, {:domain_progress, id, stage}) end

    case action do
      "status" ->
        Compose.run_action(instance, "status")

      "start" ->
        RestartGuard.start(instance)

      "stop" ->
        RestartGuard.stop(instance)

      "diagnostics" ->
        Backup.diagnostics(instance)

      "backup" ->
        Backup.run(instance, args, id, progress)

      "backup_database" ->
        Backup.run_database(instance, args, id, progress)

      "instance_create" ->
        Managed.create(instance, args, progress)

      "instance_cleanup" ->
        Managed.cleanup(instance, progress)

      "instance_delete" ->
        Deletion.run(instance, id, progress)

      "instance_update" ->
        Update.run(instance, args, id, progress)

      action when action in @domain_actions ->
        Domains.run_action(instance, action, args, progress)

      "protection_http_apply_v1" ->
        Protection.apply(instance, args)

      "protection_http_revoke_v1" ->
        Protection.revoke(instance, args)

      _ ->
        {:error, %{"reason" => "unsupported command action"}}
    end
  end
end
