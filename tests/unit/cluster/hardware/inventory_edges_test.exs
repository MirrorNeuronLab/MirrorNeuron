defmodule MirrorNeuron.Cluster.Hardware.InventoryEdgesTest do
  use ExUnit.Case, async: true
  alias MirrorNeuron.Cluster.Hardware.GpuParsers

  test "mixed PCI output preserves slot identity and attaches ROCm only to AMD" do
    inventory = """
    00:1f.0 Audio device: Intel Corporation Audio
    01:00.0 VGA compatible controller: NVIDIA Corporation [RTX 4090]
    02:00.0 Display controller: Unknown Display Adapter
    03:00.0 3D controller: Advanced Micro Devices [AMD/ATI] Navi 31
    04:00.0 Display controller: Intel Corporation [Arc Graphics]
    """

    assert [nvidia, amd, intel] = GpuParsers.parse_lspci_gpu(inventory, "6.2")
    assert %{id: "pci-01:00.0", index: 0, vendor: "nvidia", api_version: nil} = nvidia
    assert %{id: "pci-03:00.0", index: 1, vendor: "amd", driver: "rocm", api_version: "6.2"} = amd
    assert %{id: "pci-04:00.0", index: 2, vendor: "intel", api_version: nil} = intel
    assert intel.model =~ "Arc Graphics"
    assert nvidia.model =~ "RTX 4090"

    for gpu <- [nvidia, amd, intel] do
      assert is_nil(gpu.memory_free_mb)
      assert is_nil(gpu.memory_total_mb)
    end
  end

  test "blank system profiler output retains only the shared memory hint" do
    assert [
             %{
               id: "metal-0",
               name: "Unknown macOS GPU",
               memory_total_mb: 8192,
               memory_free_mb: nil
             }
           ] =
             GpuParsers.parse_darwin_gpu("Chipset Model:  \nDisplays:", %{total_mb: 8192})

    assert [] == GpuParsers.parse_lspci_gpu("malformed Display controller\nno device")
  end
end
