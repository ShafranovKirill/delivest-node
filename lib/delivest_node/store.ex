defmodule DelivestNode.Store do
  @moduledoc "Atomic, private JSON files for local node state."

  def read(path, default) do
    case File.read(path) do
      {:ok, content} -> Jason.decode(content)
      {:error, :enoent} -> {:ok, default}
      error -> error
    end
  end

  def write(path, value) do
    dir = Path.dirname(path)
    temp = path <> "." <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower) <> ".tmp"

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         {:ok, file} <- File.open(temp, [:write, :binary, :exclusive]),
         :ok <- write_file(file, Jason.encode!(value)),
         :ok <- File.chmod(temp, 0o600),
         :ok <- File.rename(temp, path) do
      :ok
    else
      error ->
        File.rm(temp)
        error
    end
  end

  defp write_file(file, bytes) do
    result = IO.binwrite(file, bytes)
    sync = if result == :ok, do: :file.sync(file), else: result
    File.close(file)
    sync
  end
end
