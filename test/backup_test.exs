defmodule DelivestNode.BackupTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Backup, Store}

  defmodule UploadRunner do
    def cmd("curl", ["--config", path], _options) do
      send(self(), {:curl_config, File.read!(path)})
      {"", 0}
    end
  end

  test "replay uploads the identical staged archive without stopping the project" do
    root = Path.join(System.tmp_dir!(), "node-backup-#{System.unique_integer([:positive])}")
    id = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
    operation_id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    dir = Path.join([root, "backups", id])
    File.mkdir_p!(dir)
    archive = Path.join(dir, "snapshot.tar.gz")
    File.write!(archive, "immutable snapshot")
    sha = :crypto.hash(:sha256, "immutable snapshot") |> Base.encode16(case: :lower)

    metadata = %{
      "sha256" => sha,
      "size" => byte_size("immutable snapshot"),
      "captured_at" => "2026-11-28T00:00:00Z",
      "release_version" => "1.24.0"
    }

    instance = %{
      "instance_id" => "11111111-1111-4111-8111-111111111111",
      "project_name" => "delivest-one",
      "placement_revision" => 1
    }

    old_state = Application.get_env(:delivest_node, :state_dir)
    old_url = Application.get_env(:delivest_node, :bastion_url)
    old_runner = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :state_dir, root)
    Application.put_env(:delivest_node, :bastion_url, "https://bastion.example.org")
    Application.put_env(:delivest_node, :runner, UploadRunner)

    on_exit(fn ->
      Application.put_env(:delivest_node, :state_dir, old_state)
      Application.put_env(:delivest_node, :bastion_url, old_url)
      Application.put_env(:delivest_node, :runner, old_runner)
      File.rm_rf!(root)
    end)

    assert :ok =
             Store.write(Path.join(dir, "checkpoint.json"), %{
               "stage" => "captured",
               "instance_id" => instance["instance_id"],
               "project_name" => instance["project_name"],
               "placement_revision" => 1,
               "operation_id" => operation_id,
               "before_state" => "running",
               "metadata" => metadata
             })

    args = %{
      "backup_id" => id,
      "upload_url" => "https://bastion.example.org/agent/backups/snapshots/#{id}",
      "token" => String.duplicate("a", 32)
    }

    assert {:ok, %{"sha256" => ^sha, "status" => "uploaded"}} =
             Backup.run(instance, args, operation_id, fn _ -> :ok end)

    assert_received {:curl_config, config}
    assert config =~ "Authorization: Bearer " <> args["token"]
    refute File.exists?(archive)
    assert {:complete, %{"sha256" => ^sha}} = Backup.reconcile(instance, args)
  end

  test "database backup replay uploads the same custom dump" do
    root = Path.join(System.tmp_dir!(), "node-pg-backup-#{System.unique_integer([:positive])}")
    id = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
    operation_id = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
    dir = Path.join([root, "backups", id])
    File.mkdir_p!(dir)
    dump = Path.join(dir, "database.dump")
    File.write!(dump, "PGDMPfixture")
    sha = :crypto.hash(:sha256, "PGDMPfixture") |> Base.encode16(case: :lower)

    metadata = %{
      "sha256" => sha,
      "size" => byte_size("PGDMPfixture"),
      "captured_at" => "2026-11-28T00:00:00Z",
      "release_version" => "1.24.0"
    }

    instance = %{
      "instance_id" => "11111111-1111-4111-8111-111111111111",
      "project_name" => "delivest-one",
      "placement_revision" => 1
    }

    old_state = Application.get_env(:delivest_node, :state_dir)
    old_url = Application.get_env(:delivest_node, :bastion_url)
    old_runner = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :state_dir, root)
    Application.put_env(:delivest_node, :bastion_url, "https://bastion.example.org")
    Application.put_env(:delivest_node, :runner, UploadRunner)

    on_exit(fn ->
      Application.put_env(:delivest_node, :state_dir, old_state)
      Application.put_env(:delivest_node, :bastion_url, old_url)
      Application.put_env(:delivest_node, :runner, old_runner)
      File.rm_rf!(root)
    end)

    assert :ok =
             Store.write(Path.join(dir, "checkpoint.json"), %{
               "kind" => "database",
               "stage" => "captured",
               "instance_id" => instance["instance_id"],
               "project_name" => instance["project_name"],
               "placement_revision" => 1,
               "operation_id" => operation_id,
               "metadata" => metadata
             })

    args = %{
      "backup_id" => id,
      "upload_url" => "https://bastion.example.org/agent/backups/snapshots/#{id}",
      "token" => String.duplicate("c", 32)
    }

    assert {:ok, %{"sha256" => ^sha, "status" => "uploaded"}} =
             Backup.run_database(instance, args, operation_id, fn _ -> :ok end)

    assert_received {:curl_config, config}
    assert config =~ "database.dump"
    refute File.exists?(dump)
    assert {:complete, %{"sha256" => ^sha}} = Backup.reconcile(instance, args)
  end
end
