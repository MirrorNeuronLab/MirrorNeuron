defmodule MirrorNeuron.Runner.Policy do
  @moduledoc false

  def validate_manifest(manifest) do
    manifest.nodes
    |> Enum.flat_map(&validate_node/1)
  end

  defp validate_node(node) do
    config = Map.get(node, :config) || Map.get(node, "config") || %{}
    node_id = Map.get(node, :node_id) || Map.get(node, "node_id") || "unknown"

    with "wasmtime" <- MirrorNeuron.Runner.driver(config),
         {:error, reason} <- MirrorNeuron.Sandbox.Wasmtime.validate(config) do
      ["#{node_id}: #{reason}"]
    else
      _ -> []
    end
  end
end
