defmodule Baudrate.Media.ImageLoadersTest do
  # Gate for ADR 0092: libvips loads JPEG, PNG, GIF and WebP only. The block
  # is process-global and installed at boot, so these tests read it, never
  # change it.
  use ExUnit.Case, async: true

  alias Baudrate.Media.ImageLoaders

  defp encoded(suffix) do
    {:ok, image} = Image.new(8, 8, color: :red)
    {:ok, binary} = Image.write(image, :memory, suffix: suffix)
    binary
  end

  # Decoding a pixel proves the loader ran, not only that the header parsed.
  defp decode(binary) do
    with {:ok, image} <- Image.from_binary(binary) do
      Image.get_pixel(image, 0, 0)
    end
  end

  test "the allowlist is exactly JPEG, PNG, GIF and WebP" do
    assert Enum.sort(ImageLoaders.formats()) == [:gif, :jpeg, :png, :webp]
  end

  test "installing it again succeeds" do
    assert ImageLoaders.install!() == :ok
  end

  for suffix <- [".jpg", ".png", ".gif", ".webp"] do
    test "an allowed format decodes: #{suffix}" do
      assert {:ok, _pixel} = decode(encoded(unquote(suffix)))
    end
  end

  # The load this system's libvips would perform without the block: it
  # carries a TIFF loader and writes TIFF itself.
  test "TIFF, which libvips can write, is refused on load" do
    assert {:error, _} = decode(encoded(".tif"))
  end

  test "SVG is refused" do
    svg =
      ~s(<svg xmlns="http://www.w3.org/2000/svg" width="8" height="8"><rect width="8" height="8"/></svg>)

    assert {:error, _} = decode(svg)
  end

  test "CSV and matrix text are refused" do
    assert {:error, _} = decode("1,2,3\n4,5,6\n")
    assert {:error, _} = decode("2 2\n1 2\n3 4\n")
  end
end
