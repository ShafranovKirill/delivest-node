defmodule DelivestNode.Registry do
  use GenServer

  alias DelivestNode.{Config, Store}

  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def list(server \\ __MODULE__), do: GenServer.call(server, :list)
  def get(id, server \\ __MODULE__), do: GenServer.call(server, {:get, id})
  def put(attrs, server \\ __MODULE__), do: GenServer.call(server, {:put, attrs})
  def remove(id, server \\ __MODULE__), do: GenServer.call(server, {:remove, id})

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :path, Path.join(Config.state_dir(), "instances.json"))

    case Store.read(path, %{}) do
      {:ok, instances} when is_map(instances) -> {:ok, %{path: path, instances: instances}}
      {:ok, _} -> {:stop, :invalid_registry}
      error -> {:stop, error}
    end
  end

  @impl true
  def handle_call(:list, _from, state), do: {:reply, Map.values(state.instances), state}
  def handle_call({:get, id}, _from, state), do: {:reply, Map.fetch(state.instances, id), state}

  def handle_call({:put, attrs}, _from, state) do
    with {:ok, instance} <- normalize(attrs),
         false <- DelivestNode.Deletion.tombstoned?(instance["instance_id"]),
         :ok <- check_conflicts(instance, state.instances),
         :ok <- validate_files(instance) do
      existing = Map.get(state.instances, instance["instance_id"])

      cond do
        existing == instance ->
          {:reply, {:ok, instance}, state}

        existing != nil ->
          {:reply, {:error, :existing_instance_differs}, state}

        true ->
          instances = Map.put(state.instances, instance["instance_id"], instance)

          case Store.write(state.path, instances) do
            :ok -> {:reply, {:ok, instance}, %{state | instances: instances}}
            error -> {:reply, error, state}
          end
      end
    else
      true -> {:reply, {:error, :deleted_instance}, state}
      error -> {:reply, error, state}
    end
  end

  def handle_call({:remove, id}, _from, state) do
    instances = Map.delete(state.instances, id)

    case Store.write(state.path, instances) do
      :ok -> {:reply, :ok, %{state | instances: instances}}
      error -> {:reply, error, state}
    end
  end

  defp normalize(%{} = attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
    id = attrs["instance_id"]
    name = attrs["project_name"]
    dir = attrs["project_dir"]
    files = attrs["compose_files"]
    env = attrs["env_file"]
    port = attrs["gateway_port"]
    rev = attrs["placement_revision"]

    if is_binary(id) and String.match?(id, ~r/\A[0-9a-fA-F-]{36}\z/) and
         is_binary(name) and String.match?(name, ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/) and
         is_binary(dir) and Path.type(dir) == :absolute and
         is_list(files) and files != [] and
         Enum.all?(files, &(is_binary(&1) and Path.type(&1) == :absolute)) and
         (is_nil(env) or (is_binary(env) and Path.type(env) == :absolute)) and
         is_integer(port) and port in 1_024..65_535 and is_integer(rev) and rev > 0 do
      {:ok,
       %{
         "instance_id" => String.downcase(id),
         "project_name" => name,
         "project_dir" => dir,
         "compose_files" => files,
         "env_file" => env,
         "gateway_port" => port,
         "placement_revision" => rev
       }}
    else
      {:error, :invalid_instance}
    end
  end

  defp normalize(_), do: {:error, :invalid_instance}

  defp check_conflicts(instance, instances) do
    conflict =
      Enum.any?(instances, fn {id, other} ->
        id != instance["instance_id"] and
          (other["project_name"] == instance["project_name"] or
             other["gateway_port"] == instance["gateway_port"])
      end)

    if conflict, do: {:error, :resource_reserved}, else: :ok
  end

  defp validate_files(instance) do
    files = instance["compose_files"] ++ List.wrap(instance["env_file"])

    if File.dir?(instance["project_dir"]) and Enum.all?(files, &File.regular?/1),
      do: :ok,
      else: {:error, :project_files_missing}
  end
end
